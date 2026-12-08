"""Tests for companion/pair.sh and the finisher it installs.

A real sshd runs in user space on 127.0.0.1 with its own host key and
authorized_keys, so nothing on this computer's own SSH setup is touched.

    python3 -m unittest companion/test_pair.py      (needs /usr/bin/sshd)
"""

import base64
import json
import re
import os
import signal
import socket
import subprocess
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
PAIR = os.path.join(HERE, "pair.sh")
SSHD = "/usr/bin/sshd"


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def keygen(path, kind="ed25519", bits=None, comment="test"):
    args = ["ssh-keygen", "-q", "-t", kind, "-N", "", "-C", comment, "-f", path]
    if bits:
        args += ["-b", str(bits)]
    subprocess.run(args, check=True)
    with open(path + ".pub") as f:
        return f.read().strip()


def decode(code):
    assert code.startswith("MPX1."), code
    body = code[5:]
    return json.loads(base64.urlsafe_b64decode(body + "=" * (-len(body) % 4)))


@unittest.skipUnless(os.path.exists(SSHD), "needs /usr/bin/sshd")
class PairTest(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp(prefix="mx-pair-")
        r = self.root
        self.home = os.path.join(r, "home")
        os.makedirs(os.path.join(self.home, ".ssh"))
        os.makedirs(os.path.join(r, "tmp"))
        self.ak = os.path.join(self.home, ".ssh", "authorized_keys")
        # Some unrelated key already there, which must survive.
        self.other = keygen(os.path.join(r, "other"), comment="laptop")
        with open(self.ak, "w") as f:
            f.write(self.other + "\n")
        os.chmod(self.ak, 0o600)
        self.phone = keygen(os.path.join(r, "phone"), comment="phone")
        keygen(os.path.join(r, "hostkey"))
        self.port = free_port()
        with open(os.path.join(r, "sshd_config"), "w") as f:
            f.write(
                f"Port {self.port}\nListenAddress 127.0.0.1\nHostKey {r}/hostkey\n"
                f"PidFile {r}/sshd.pid\nAuthorizedKeysFile {self.ak}\n"
                "PasswordAuthentication no\nKbdInteractiveAuthentication no\n"
                "UsePAM no\nStrictModes no\n"
            )
        self.sshd = subprocess.Popen([SSHD, "-D", "-f", f"{r}/sshd_config", "-E", f"{r}/sshd.log"])
        for _ in range(50):
            try:
                socket.create_connection(("127.0.0.1", self.port), 0.2).close()
                break
            except OSError:
                time.sleep(0.1)
        self.pair = None

    def tearDown(self):
        if self.pair and self.pair.poll() is None:
            self.pair.kill()
            self.pair.wait()
        if self.pair:
            self.pair.stdout.close()
        self.sshd.kill()
        self.sshd.wait()
        subprocess.run(["rm", "-rf", self.root])

    # ---------------------------------------------------------------- helpers

    def env(self, seconds=300):
        env = dict(os.environ)
        env.update(
            MULTIPLEX_AUTHORIZED_KEYS=self.ak,
            MULTIPLEX_HOST_KEY=f"{self.root}/hostkey.pub",
            MULTIPLEX_PAIR_FINISH=f"{self.root}/share/pair-finish",
            MULTIPLEX_PAIR_SECONDS=str(seconds),
            MULTIPLEX_PAIR_ADDRESSES="127.0.0.1",
            MULTIPLEX_SSH_PORT=str(self.port),
            MULTIPLEX_PAIR_PLAIN="1",
            TMPDIR=f"{self.root}/tmp",
        )
        return env

    def start_pair(self, seconds=300):
        """Runs pair.sh until it shows the code; returns the decoded code."""
        self.pair = subprocess.Popen(
            ["sh", PAIR], env=self.env(seconds), stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True
        )
        self.output = []
        for line in self.pair.stdout:
            self.output.append(line)
            if line.startswith("MPX1."):
                self.code_text = line.strip()
                code = decode(self.code_text)
                key = f"{self.root}/onetime"
                with open(key, "w") as f:
                    f.write(code["key"])
                os.chmod(key, 0o600)
                # The phone pins the host key from the code: nothing else is trusted.
                with open(f"{self.root}/known_hosts", "w") as f:
                    f.write(f"[127.0.0.1]:{code['port']} {code['hostKey']}\n")
                return code
        self.fail("pair.sh showed no code:\n" + "".join(self.output))

    def finish_pair(self, timeout=15):
        rest, _ = self.pair.communicate(timeout=timeout)
        return self.pair.returncode, "".join(self.output) + rest

    def ssh(self, key, command=None, stdin=None, extra=()):
        args = [
            "ssh", "-p", str(self.port), "-i", key, "-o", "BatchMode=yes", "-o", "IdentitiesOnly=yes",
            "-o", "StrictHostKeyChecking=yes", "-o", f"UserKnownHostsFile={self.root}/known_hosts",
            "-o", "LogLevel=ERROR", "-T", *extra, f"{os.environ['USER']}@127.0.0.1",
        ]
        if command is not None:
            args.append(command)
        return subprocess.run(args, input=stdin or "", capture_output=True, text=True, timeout=20)

    def keys(self):
        with open(self.ak) as f:
            return f.read()

    def onetime_lines(self):
        return [l for l in self.keys().splitlines() if "multiplex-pair-" in l]

    # ---------------------------------------------------------------- tests

    def test_code_carries_what_the_phone_needs(self):
        code = self.start_pair()
        self.assertEqual(code["v"], 1)
        self.assertRegex(code["id"], r"^[0-9a-f]{32}$")
        self.assertEqual(code["user"], os.environ["USER"])
        self.assertEqual(code["addresses"], ["127.0.0.1"])
        self.assertEqual(code["port"], self.port)
        with open(f"{self.root}/hostkey.pub") as f:
            self.assertEqual(code["hostKey"], " ".join(f.read().split()[:2]))
        self.assertIn("BEGIN OPENSSH PRIVATE KEY", code["key"])
        self.assertAlmostEqual(code["exp"], time.time() + 300, delta=10)
        self.assertNotIn("=", self.code_text)
        # The one-time line is locked down.
        [line] = self.onetime_lines()
        self.assertRegex(
            line,
            r'^restrict,expiry-time="\d{14}Z",command="' + self.root + r'/share/pair-finish '
            + code["id"] + " " + self.ak + r'" ssh-ed25519 \S+ multiplex-pair-' + code["id"] + "$",
        )
        self.assertEqual(oct(os.stat(f"{self.root}/share/pair-finish").st_mode & 0o777), "0o700")

    def test_pairing_adds_the_phone_and_spends_the_code(self):
        code = self.start_pair()
        r = self.ssh(f"{self.root}/onetime", self.phone)
        self.assertEqual(r.stdout.strip(), "paired", r.stderr)
        status, out = self.finish_pair()
        self.assertEqual(status, 0, out)
        self.assertIn("Paired.", out)
        keys = self.keys()
        self.assertIn(self.other, keys)
        self.assertIn(" ".join(self.phone.split()[:2]) + " multiplex-phone-" + code["id"], keys)
        self.assertNotIn("phone\n", keys.replace("multiplex-phone-", ""))  # the phone's own comment is dropped
        self.assertEqual(self.onetime_lines(), [])
        # The phone's key now logs in for real...
        r = self.ssh(f"{self.root}/phone", "echo hello")
        self.assertEqual(r.stdout.strip(), "hello", r.stderr)
        # ...and the one-time key does not work any more.
        r = self.ssh(f"{self.root}/onetime", self.phone)
        self.assertEqual(r.returncode, 255)
        self.assertEqual(os.listdir(f"{self.root}/tmp"), [])

    def test_key_on_standard_input_works_too(self):
        self.start_pair()
        r = self.ssh(f"{self.root}/onetime", stdin=self.phone + "\n")
        self.assertEqual(r.stdout.strip(), "paired", r.stderr)
        self.assertEqual(self.finish_pair()[0], 0)

    def test_one_time_key_runs_nothing_else(self):
        self.start_pair()
        before = self.keys()
        pwned = f"{self.root}/pwned"
        rsa_short = keygen(f"{self.root}/short", "rsa", 1024)
        ed_blob = self.phone.split()[1]
        bad = [
            "id",
            "cat /etc/passwd",
            f"sh -c 'touch {pwned}'",
            f"touch {pwned}",
            f"{self.phone}; touch {pwned}",
            f"{self.phone} $(touch {pwned})",
            f"{self.phone} `touch {pwned}`",
            f'command="touch {pwned}" {self.phone}',
            f"restrict {self.phone}",
            f"ssh-ed25519 $(touch {pwned})",
            f"ssh-ed25519 AAAA",
            f"ssh-rsa {ed_blob}",  # type does not match the key inside
            f"ssh-dss {ed_blob}",
            rsa_short,
            "ssh-ed25519 " + base64.b64encode(b"\0\0\0\x0bssh-ed25519\0\0\0\x20" + b"x" * 10).decode(),
            "ssh-ed25519 " + "A" * 9000,
        ]
        for command in bad:
            with self.subTest(command=command):
                r = self.ssh(f"{self.root}/onetime", command)
                self.assertNotEqual(r.returncode, 0)
                self.assertNotIn("paired", r.stdout)
                self.assertNotIn("root:", r.stdout)
                self.assertFalse(os.path.exists(pwned))
                self.assertEqual(self.keys(), before)
        # Two keys smuggled as two lines, on standard input.
        r = self.ssh(f"{self.root}/onetime", stdin=f"{self.phone}\n{self.other}\n")
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(self.keys(), before)
        # No port forwarding, no pty.
        r = self.ssh(f"{self.root}/onetime", extra=("-W", f"127.0.0.1:{self.port}"))
        self.assertNotEqual(r.returncode, 0)
        self.assertNotIn("SSH-2.0", r.stdout)
        r = subprocess.run(
            ["ssh", "-p", str(self.port), "-i", f"{self.root}/onetime", "-o", "BatchMode=yes",
             "-o", f"UserKnownHostsFile={self.root}/known_hosts", "-tt", f"{os.environ['USER']}@127.0.0.1", "tty"],
            input="", capture_output=True, text=True, timeout=20,
        )
        self.assertNotIn("/dev/pts", r.stdout)
        # Still usable for the real thing afterwards.
        r = self.ssh(f"{self.root}/onetime", self.phone)
        self.assertEqual(r.stdout.strip(), "paired", r.stderr)

    def test_expired_line_is_refused(self):
        self.start_pair()
        with open(self.ak) as f:
            text = f.read()
        with open(self.ak, "w") as f:
            f.write(re.sub(r'expiry-time="\d+Z"', 'expiry-time="20200101000000Z"', text))
        r = self.ssh(f"{self.root}/onetime", self.phone)
        self.assertEqual(r.returncode, 255)
        self.assertNotIn("paired", r.stdout)

    def test_timeout_cleans_up(self):
        self.start_pair(seconds=3)
        self.assertEqual(len(self.onetime_lines()), 1)
        status, out = self.finish_pair()
        self.assertEqual(status, 1)
        self.assertIn("expired", out)
        self.assertEqual(self.onetime_lines(), [])
        self.assertIn(self.other, self.keys())
        self.assertEqual(os.listdir(f"{self.root}/tmp"), [])
        self.assertFalse(os.path.exists(self.ak + ".multiplex-lock"))
        r = self.ssh(f"{self.root}/onetime", self.phone)
        self.assertEqual(r.returncode, 255)

    def test_interrupt_cleans_up(self):
        self.start_pair()
        self.pair.send_signal(signal.SIGINT)
        self.finish_pair()
        self.assertEqual(self.onetime_lines(), [])
        self.assertEqual(os.listdir(f"{self.root}/tmp"), [])

    def test_the_full_program_pairs_where_it_is_installed(self):
        bin_dir = f"{self.root}/bin"
        os.makedirs(bin_dir)
        with open(f"{bin_dir}/multiplex", "w") as f:
            f.write('#!/bin/sh\necho "full program: $*"\n')
        os.chmod(f"{bin_dir}/multiplex", 0o755)
        env = self.env()
        env.pop("MULTIPLEX_PAIR_PLAIN")
        env["PATH"] = f"{bin_dir}:{env['PATH']}"
        out = subprocess.run(["sh", PAIR], env=env, capture_output=True, text=True, timeout=10)
        self.assertEqual(out.stdout.strip(), "full program: pair")
        with open(self.ak) as f:
            self.assertNotIn("multiplex-pair-", f.read())

    def test_finisher_alone_refuses_a_spent_or_unknown_id(self):
        code = self.start_pair()
        finish = f"{self.root}/share/pair-finish"
        run = lambda *args, stdin=self.phone: subprocess.run(
            [finish, *args], input=stdin, capture_output=True, text=True, env={"PATH": "/usr/bin:/bin"}
        )
        self.assertNotEqual(run("0" * 32, self.ak).returncode, 0)  # no such pairing
        self.assertNotEqual(run("../../etc", self.ak).returncode, 0)
        self.assertNotEqual(run(code["id"], "relative/path").returncode, 0)
        self.assertNotEqual(run(code["id"], self.ak + ";touch x").returncode, 0)
        self.assertEqual(run(code["id"], self.ak).stdout.strip(), "paired")
        self.assertNotEqual(run(code["id"], self.ak).returncode, 0)  # spent
        self.assertEqual(self.keys().count(self.phone.split()[1]), 1)


if __name__ == "__main__":
    unittest.main()
