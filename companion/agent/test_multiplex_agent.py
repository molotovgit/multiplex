"""Tests for multiplex-agent: two fake machines share a local bare repository
as the hub. Run with: python3 -m unittest discover companion/agent"""

import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).parent))
import multiplex_agent as agent  # noqa: E402

# Never touch a real tmux the tests happen to run in.
os.environ.pop("TMUX", None)
os.environ.pop("TMUX_PANE", None)


class Machine:
    """A fake home folder; `use()` makes the agent run as this machine."""

    def __init__(self, root: Path, name: str, remote: str):
        self.home = root / name / "home" / name
        self.home.mkdir(parents=True)
        self.name = name
        self.remote = remote

    def use(self):
        return mock.patch.dict(os.environ, {"HOME": str(self.home), "CLAUDE_CONFIG_DIR": "", "CODEX_HOME": ""})

    @property
    def claude(self) -> Path:
        return self.home / ".claude"

    @property
    def codex(self) -> Path:
        return self.home / ".codex"

    def write(self, rel: str, text: str) -> Path:
        p = self.home / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)
        return p

    def project(self, rel: str) -> Path:
        return self.claude / "projects" / agent.encode_path(str(self.home) + "/" + rel)

    def cfg(self, **over):
        return {**agent.DEFAULTS, "machine": self.name, "remote": self.remote, **over}

    def sync(self, **over):
        with self.use():
            return agent.do_sync(self.cfg(**over))


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.hub = self.root / "hub.git"
        subprocess.run(["git", "init", "-q", "--bare", "-b", "memory", str(self.hub)], check=True)
        self.a = Machine(self.root, "alpha", str(self.hub))
        self.b = Machine(self.root, "beta", str(self.hub))
        os.environ.pop("CLAUDE_CONFIG_DIR", None)

    def hub_tree(self) -> set[str]:
        """Every file in the hub's memory branch."""
        proc = subprocess.run(
            ["git", "-C", str(self.hub), "ls-tree", "-r", "--name-only", "memory"], capture_output=True, text=True
        )
        return set(proc.stdout.split())

    def hub_text(self, path: str) -> str:
        return subprocess.run(
            ["git", "-C", str(self.hub), "show", f"memory:{path}"], capture_output=True, text=True, check=True
        ).stdout

    def tearDown(self):
        self.tmp.cleanup()


class PathsTest(unittest.TestCase):
    def test_project_names_travel_between_home_folders(self):
        name = agent.encode_path("/home/amir/Work/app")
        portable = agent.portable_project(name, "/home/amir")
        self.assertEqual(portable, "~-Work-app")
        self.assertEqual(agent.local_project(portable, "/root"), agent.encode_path("/root/Work/app"))
        self.assertEqual(agent.portable_project(agent.encode_path("/home/amir"), "/home/amir"), "~")
        # A folder outside home stays as it is.
        self.assertEqual(agent.portable_project("-srv-app", "/home/amir"), "-srv-app")
        # /home/amirx is not inside /home/amir.
        self.assertEqual(agent.portable_path("/home/amirx/a", "/home/amir"), "/home/amirx/a")
        self.assertEqual(agent.local_path("~/Work", "/root"), "/root/Work")


class SyncTest(Base):
    def test_memory_written_on_one_machine_appears_on_the_other(self):
        (self.a.claude).mkdir(parents=True)
        (self.a.claude / "CLAUDE.md").write_text("# rules\nbe brief\n")
        mem = self.a.project("Work/app") / "memory"
        mem.mkdir(parents=True)
        (mem / "MEMORY.md").write_text("- [x](x.md)\n")
        (self.a.claude / "skills" / "deploy").mkdir(parents=True)
        (self.a.claude / "skills" / "deploy" / "SKILL.md").write_text("deploy")
        self.assertTrue(self.a.sync()["ok"])

        self.assertTrue(self.b.sync()["ok"])
        self.assertEqual((self.b.claude / "CLAUDE.md").read_text(), "# rules\nbe brief\n")
        self.assertEqual((self.b.project("Work/app") / "memory" / "MEMORY.md").read_text(), "- [x](x.md)\n")
        self.assertTrue((self.b.claude / "skills" / "deploy" / "SKILL.md").exists())

    def test_backups_never_land_on_main(self):
        """GitHub counts the default branch (main) as the owner's work."""
        self.a.write(".claude/CLAUDE.md", "one\n")
        self.assertTrue(self.a.sync()["ok"])
        heads = subprocess.run(["git", "-C", str(self.hub), "branch", "--format=%(refname:short)"], capture_output=True, text=True).stdout.split()
        self.assertEqual(heads, ["memory"])

    def test_an_old_hub_on_main_moves_to_memory_and_main_is_left_alone(self):
        # An old agent's hub: the memory on main.
        self.a.write(".claude/CLAUDE.md", "old rules\n")
        self.assertTrue(self.a.sync()["ok"])
        git = lambda *a: subprocess.run(["git", "-C", str(self.hub), *a], capture_output=True, text=True, check=True).stdout.strip()
        git("branch", "-m", "memory", "main")
        old_main = git("rev-parse", "main")

        # A new machine picks the memory up from main ...
        self.assertTrue(self.b.sync()["ok"])
        self.assertEqual((self.b.claude / "CLAUDE.md").read_text(), "old rules\n")
        # ... and its first sync makes memory, with main's history kept.
        self.assertEqual(git("rev-parse", "memory"), old_main)
        self.b.write(".claude/CLAUDE.md", "new rules\n")
        self.assertTrue(self.b.sync()["ok"])
        self.assertEqual(git("rev-parse", "main"), old_main)
        self.assertEqual(self.hub_text("claude/CLAUDE.md"), "new rules\n")
        # Once memory exists, main is ignored.
        self.assertTrue(self.a.sync()["ok"])
        self.assertEqual((self.a.claude / "CLAUDE.md").read_text(), "new rules\n")

    def test_machine_state_is_never_synced(self):
        self.a.claude.mkdir(parents=True)
        (self.a.claude / ".credentials.json").write_text("secret")
        (self.a.claude / "settings.json").write_text("{}")
        (self.a.claude / "CLAUDE.md").write_text("x")
        self.a.sync()
        self.b.sync()
        self.assertFalse((self.b.claude / ".credentials.json").exists())
        self.assertFalse((self.b.claude / "settings.json").exists())

    def test_both_machines_editing_memory_keeps_both_lines(self):
        for m in (self.a, self.b):
            m.claude.mkdir(parents=True)
        (self.a.claude / "CLAUDE.md").write_text("base\n")
        self.a.sync()
        self.b.sync()
        (self.a.claude / "CLAUDE.md").write_text("base\nfrom alpha\n")
        (self.b.claude / "CLAUDE.md").write_text("base\nfrom beta\n")
        self.assertTrue(self.a.sync()["ok"])
        self.assertTrue(self.b.sync()["ok"])
        self.assertTrue(self.a.sync()["ok"])
        for m in (self.a, self.b):
            text = (m.claude / "CLAUDE.md").read_text()
            self.assertIn("from alpha", text)
            self.assertIn("from beta", text)

    def test_deleting_on_one_machine_deletes_everywhere(self):
        self.a.claude.mkdir(parents=True)
        (self.a.claude / "commands").mkdir()
        (self.a.claude / "commands" / "old.md").write_text("old")
        self.a.sync()
        self.b.sync()
        self.assertTrue((self.b.claude / "commands" / "old.md").exists())
        (self.b.claude / "commands" / "old.md").unlink()
        self.b.sync()
        self.a.sync()
        self.assertFalse((self.a.claude / "commands" / "old.md").exists())

    def test_changed_here_deleted_there_keeps_the_change(self):
        self.a.claude.mkdir(parents=True)
        (self.a.claude / "CLAUDE.md").write_text("v1\n")
        self.a.sync()
        self.b.sync()
        (self.b.claude / "CLAUDE.md").unlink()
        self.b.sync()
        (self.a.claude / "CLAUDE.md").write_text("v2\n")
        result = self.a.sync()
        self.assertTrue(result["ok"], result)
        self.assertEqual((self.a.claude / "CLAUDE.md").read_text(), "v2\n")

    def test_sessions_follow_the_setting(self):
        proj = self.a.project("Work/app")
        proj.mkdir(parents=True)
        line = {
            "type": "user",
            "cwd": str(self.a.home / "Work/app"),
            "gitBranch": "main",
            "message": {"content": "fix the login bug"},
        }
        (proj / "1234abcd-0000.jsonl").write_text(json.dumps(line) + "\n")
        self.a.sync(sessions=False)
        self.b.sync()
        self.assertFalse((self.b.project("Work/app") / "1234abcd-0000.jsonl").exists())
        self.a.sync(sessions=True)
        self.b.sync()
        self.assertTrue((self.b.project("Work/app") / "1234abcd-0000.jsonl").exists())

    def session_line(self, text: str) -> str:
        return json.dumps({"type": "user", "cwd": str(self.a.home / "Work/app"), "message": {"content": text}}) + "\n"

    def hub_names(self) -> list[str]:
        return subprocess.run(["git", "-C", str(self.hub), "ls-tree", "-r", "--name-only", "memory"], capture_output=True, text=True).stdout.split()

    def hub_session(self, key_end: str) -> bytes:
        import gzip

        parts = sorted(n for n in self.hub_names() if f"{key_end}.parts/" in n)
        self.assertTrue(parts, key_end)
        blob = lambda n: subprocess.run(["git", "-C", str(self.hub), "show", f"memory:{n}"], capture_output=True, check=True).stdout
        return b"".join(gzip.decompress(blob(n)) for n in parts)

    def last_commit_files(self) -> list[str]:
        return subprocess.run(
            ["git", "-C", str(self.hub), "show", "--name-only", "--format=", "memory"], capture_output=True, text=True
        ).stdout.split()

    def test_sessions_go_to_the_hub_in_compressed_pieces_and_memory_stays_plain(self):
        proj = self.a.project("Work/app")
        (proj / "memory").mkdir(parents=True)
        (proj / "memory" / "MEMORY.md").write_text("- plain note\n")
        body = self.session_line("x" * 200) * 2000
        (proj / "1234abcd-0000.jsonl").write_text(body)
        with mock.patch.object(agent, "PART_SIZE", 64 * 1024):
            self.assertTrue(self.a.sync()["ok"])

            names = self.hub_names()
            self.assertGreater(len([n for n in names if "1234abcd-0000.jsonl.parts/" in n]), 3)
            self.assertFalse(any(n.endswith(("1234abcd-0000.jsonl", "1234abcd-0000.jsonl.gz")) for n in names))
            self.assertEqual(self.hub_session("1234abcd-0000.jsonl").decode(), body)
            memory = next(n for n in names if n.endswith("memory/MEMORY.md"))
            self.assertEqual(self.hub_text(memory), "- plain note\n")

            # The other machine gets the session back as plain text.
            self.assertTrue(self.b.sync()["ok"])
            self.assertEqual((self.b.project("Work/app") / "1234abcd-0000.jsonl").read_text(), body)

            # A new turn appended: only the last piece is uploaded again.
            with (proj / "1234abcd-0000.jsonl").open("a") as f:
                f.write(self.session_line("one more turn"))
            self.assertTrue(self.a.sync()["ok"])
            pieces = [n for n in self.last_commit_files() if ".parts/" in n]
            self.assertEqual(len(pieces), 1, pieces)
            self.assertTrue(self.b.sync()["ok"])
            self.assertEqual((self.b.project("Work/app") / "1234abcd-0000.jsonl").read_text(), body + self.session_line("one more turn"))

            # Nothing changed: no new commit.
            count = lambda: subprocess.run(["git", "-C", str(self.hub), "rev-list", "--count", "memory"], capture_output=True, text=True).stdout
            before = count()
            self.assertTrue(self.a.sync()["ok"])
            self.assertTrue(self.b.sync()["ok"])
            self.assertEqual(count(), before)

            # A session deleted on one machine leaves the hub.
            (proj / "1234abcd-0000.jsonl").unlink()
            self.assertTrue(self.a.sync()["ok"])
            self.assertFalse(any("1234abcd-0000" in n for n in self.hub_names() if n.startswith("claude/")))
            self.assertTrue(self.b.sync()["ok"])
            self.assertFalse((self.b.project("Work/app") / "1234abcd-0000.jsonl").exists())

    def test_unchanged_files_are_not_read_or_copied_again(self):
        proj = self.a.project("Work/app")
        (proj / "memory").mkdir(parents=True)
        for i in range(5):
            (proj / "memory" / f"note{i}.md").write_text(f"note {i}\n")
        self.assertTrue(self.a.sync()["ok"])
        self.assertTrue(self.b.sync()["ok"])

        (proj / "memory" / "note2.md").write_text("note 2, edited\n")
        read = mock.Mock(wraps=agent.hub_bytes)
        with mock.patch.object(agent, "hub_bytes", read):
            self.assertTrue(self.a.sync()["ok"])
        self.assertEqual([c.args[0].split("/")[-1] for c in read.call_args_list], ["note2.md"])

        copied = mock.Mock(wraps=agent.read_hub)
        with mock.patch.object(agent, "read_hub", copied):
            self.assertTrue(self.b.sync()["ok"])
        self.assertEqual({c.args[0].split("/")[-1] for c in copied.call_args_list}, {"note2.md"})
        self.assertEqual((self.b.project("Work/app") / "memory" / "note2.md").read_text(), "note 2, edited\n")

    def test_a_sync_talks_to_the_hub_once_before_pushing(self):
        self.a.write(".claude/CLAUDE.md", "rules\n")
        self.assertTrue(self.a.sync()["ok"])
        calls = []
        real = agent.git

        def spy(cfg, *args, **kw):
            calls.append(args[0])
            return real(cfg, *args, **kw)

        self.a.write(".claude/CLAUDE.md", "rules, edited\n")
        with mock.patch.object(agent, "git", spy):
            self.assertTrue(self.a.sync()["ok"])
        self.assertEqual([c for c in calls if c in ("fetch", "ls-remote", "push")], ["fetch", "push"])

    def test_sessions_an_older_agent_stored_get_put_in_pieces(self):
        import gzip

        proj = self.a.project("Work/app")
        proj.mkdir(parents=True)
        (proj / "1234abcd-0000.jsonl").write_text(self.session_line("plain"))
        (proj / "5678abcd-0000.jsonl").write_text(self.session_line("packed whole"))
        # What older agents pushed: one session plain (before 1.4), one packed whole (1.4).
        with self.a.use(), mock.patch.object(agent, "is_session_file", lambda path: False):
            self.assertTrue(agent.do_sync(self.a.cfg())["ok"])
        hub_copy = self.root / "old"
        subprocess.run(["git", "clone", "-q", "-b", "memory", str(self.hub), str(hub_copy)], check=True)
        old = next(hub_copy.rglob("5678abcd-0000.jsonl"))
        old.with_name(old.name + ".gz").write_bytes(gzip.compress(old.read_bytes()))
        old.unlink()
        g = lambda *cmd: subprocess.run(["git", "-C", str(hub_copy), *cmd], capture_output=True, text=True, check=True).stdout.strip()
        g("add", "-A")
        commit = g("-c", "user.name=t", "-c", "user.email=t@example.com", "commit-tree", g("write-tree"), "-p", "HEAD", "-m", "1.4")
        g("push", "-q", "origin", f"{commit}:refs/heads/memory")

        self.assertTrue(self.b.sync()["ok"])
        self.assertEqual((self.b.project("Work/app") / "1234abcd-0000.jsonl").read_text(), self.session_line("plain"))
        self.assertEqual((self.b.project("Work/app") / "5678abcd-0000.jsonl").read_text(), self.session_line("packed whole"))
        names = [n for n in self.hub_names() if n.startswith("claude/")]
        self.assertTrue(all(".parts/" in n for n in names if "abcd-0000" in n), names)
        self.assertEqual(self.hub_session("5678abcd-0000.jsonl").decode(), self.session_line("packed whole"))

    def test_a_long_transcript_is_read_only_at_its_start_and_end(self):
        t = self.root / "long.jsonl"
        first = {"type": "user", "cwd": "/work/app", "gitBranch": "main", "message": {"content": "add dark mode"}}
        filler = {"type": "assistant", "message": {"content": "z" * 1000}}
        last = {"type": "assistant", "gitBranch": "feat/dark"}
        t.write_text(json.dumps(first) + "\n" + (json.dumps(filler) + "\n") * 3000 + json.dumps(last) + "\n")
        opened = mock.Mock(wraps=json.loads)
        with mock.patch.object(agent.json, "loads", opened):
            info = agent.read_transcript(t)
        self.assertEqual((info["cwd"], info["title"], info["branch"]), ("/work/app", "add dark mode", "feat/dark"))
        self.assertLess(opened.call_count, 1000)

    def test_unchanged_pieces_are_checked_without_unpacking(self):
        proj = self.a.project("Work/app")
        proj.mkdir(parents=True)
        body = self.session_line("w" * 100) * 500
        (proj / "1234abcd-0000.jsonl").write_text(body)
        with mock.patch.object(agent, "PART_SIZE", 8 * 1024):
            self.assertTrue(self.a.sync()["ok"])
            with (proj / "1234abcd-0000.jsonl").open("a") as f:
                f.write(self.session_line("next"))
            with mock.patch.object(agent, "unpack", wraps=agent.unpack) as unpacked:
                self.assertTrue(self.a.sync()["ok"])
            self.assertEqual(unpacked.call_count, 0)
            self.assertEqual(self.hub_session("1234abcd-0000.jsonl").decode(), body + self.session_line("next"))

    def test_the_hub_connection_is_shared_between_fetch_and_push(self):
        short = tempfile.mkdtemp(dir="/tmp")
        self.addCleanup(os.rmdir, short)
        with self.a.use(), mock.patch.dict(os.environ, {"XDG_RUNTIME_DIR": short}):
            ssh = agent.git_env({**self.a.cfg(), "key": "/k"})["GIT_SSH_COMMAND"]
            self.assertIn("ControlMaster=auto", ssh)
            self.assertIn("ControlPersist=60", ssh)
            self.assertIn(f"ControlPath={short}/multiplex-ssh-%C", ssh)
        # A path too long for a socket: no sharing, sync still works.
        with self.a.use(), mock.patch.dict(os.environ, {"XDG_RUNTIME_DIR": ""}):
            ssh = agent.git_env({**self.a.cfg(), "key": "/k"})["GIT_SSH_COMMAND"]
            self.assertNotIn("ControlMaster", ssh)

    def test_history_shows_a_session_as_one_file_with_its_text(self):
        proj = self.a.project("Work/app")
        proj.mkdir(parents=True)
        body = self.session_line("y" * 300) * 400
        (proj / "1234abcd-0000.jsonl").write_text(body)
        with mock.patch.object(agent, "PART_SIZE", 16 * 1024):
            self.assertTrue(self.a.sync()["ok"])
            with self.a.use():
                versions = agent.cmd_history(self.a.cfg())["versions"]
                paths = [f["path"] for f in versions[0]["files"] if f["path"].startswith("claude/")]
                self.assertEqual(len(paths), 1)
                self.assertTrue(paths[0].endswith("1234abcd-0000.jsonl"))
                shown = agent.cmd_show(self.a.cfg(), versions[0]["rev"], paths[0])
        self.assertTrue(shown["exists"])
        self.assertEqual(shown["text"], body[: len(shown["text"])])

    def test_sync_off_does_nothing(self):
        self.a.claude.mkdir(parents=True)
        (self.a.claude / "CLAUDE.md").write_text("x")
        self.assertEqual(self.a.sync(sync=False)["skipped"], "sync is off")
        self.assertEqual(
            subprocess.run(
                ["git", "-C", str(self.hub), "rev-parse", "-q", "--verify", "memory"], capture_output=True
            ).returncode,
            1,
        )

    def test_unreachable_hub_reports_an_error(self):
        self.a.claude.mkdir(parents=True)
        (self.a.claude / "CLAUDE.md").write_text("x")
        result = self.a.sync(remote=str(self.root / "missing.git"))
        self.assertFalse(result["ok"])
        with self.a.use():
            status = json.loads(agent.status_path().read_text())
        self.assertTrue(status["last_error"])


class SessionsTest(Base):
    def test_a_running_ai_is_named_after_its_session(self):
        proj = self.a.project("Work/app")
        proj.mkdir(parents=True)
        sid = "5f2a9c1e-aaaa-bbbb-cccc-000000000002"
        line = {"type": "user", "cwd": str(self.a.home / "Work/app"), "message": {"content": "add dark mode to the settings"}}
        (proj / f"{sid}.jsonl").write_text(json.dumps(line) + "\n")
        with self.a.use():
            self.assertEqual(agent.live_title("claude", sid), "add dark mode to the settings")
            self.assertEqual(agent.live_title("claude", "5f2a9c1e-0000-0000-0000-00000000dead"), "")
            self.assertEqual(agent.live_title("claude", ""), "")
            self.assertEqual(agent.live_title("nonsense", sid), "")

    def test_a_session_from_one_machine_can_be_resumed_on_another(self):
        proj = self.a.project("Work/app")
        proj.mkdir(parents=True)
        sid = "5f2a9c1e-aaaa-bbbb-cccc-000000000001"
        lines = [
            {
                "type": "user",
                "cwd": str(self.a.home / "Work/app"),
                "gitBranch": "feat/x",
                "message": {"content": "add dark mode"},
            },
            {"type": "assistant", "cwd": str(self.a.home / "Work/app")},
        ]
        (proj / f"{sid}.jsonl").write_text("".join(json.dumps(x) + "\n" for x in lines))
        self.a.sync()

        with self.b.use():
            self.b.claude.mkdir(parents=True)
            cfg = self.b.cfg()
            listed = agent.cmd_sessions_list(cfg, 10)
            self.assertEqual(listed["sessions"], [])
            prepared = agent.cmd_sessions_prepare(cfg, sid)
            self.assertTrue(prepared["ok"], prepared)
            self.assertEqual(prepared["cwd"], str(self.b.home / "Work/app"))
            self.assertEqual(prepared["branch"], "feat/x")
            self.assertEqual(prepared["title"], "add dark mode")
            self.assertIn(f"claude --resume {sid}", prepared["command"])
            self.assertTrue((self.b.project("Work/app") / f"{sid}.jsonl").exists())
            time.sleep(1.1)
            os.utime(self.b.project("Work/app") / f"{sid}.jsonl")
            listed = agent.cmd_sessions_list(cfg, 10)
            self.assertEqual([s["id"] for s in listed["sessions"]], [sid])
            # Pulled from the hub, it is still the other machine's session.
            self.assertEqual(listed["sessions"][0]["machine"], "alpha")

    def test_bad_session_ids_are_refused(self):
        with self.a.use():
            self.assertFalse(agent.cmd_sessions_prepare(self.a.cfg(), "x; rm -rf ~")["ok"])


class HooksTest(Base):
    def test_hooks_are_added_once_and_removed_cleanly(self):
        with self.a.use():
            self.a.claude.mkdir(parents=True)
            mine = {"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "say done"}]}]}, "model": "opus"}
            agent.settings_path().write_text(json.dumps(mine))
            cfg = self.a.cfg(root=True)
            agent.install_hooks(cfg)
            agent.install_hooks(cfg)
            settings = json.loads(agent.settings_path().read_text())
            self.assertEqual(len(settings["hooks"]["Stop"]), 2)
            self.assertEqual(len(settings["hooks"]["PermissionRequest"]), 1)
            self.assertTrue(settings["env"]["SUDO_ASKPASS"].endswith("askpass"))
            self.assertTrue(agent.hooks_installed())
            agent.uninstall_hooks()
            self.assertEqual(json.loads(agent.settings_path().read_text()), mine)

    def test_broken_settings_are_left_alone(self):
        with self.a.use():
            self.a.claude.mkdir(parents=True)
            agent.settings_path().write_text("{not json")
            with self.assertRaises(agent.SyncError):
                agent.install_hooks(self.a.cfg())
            self.assertEqual(agent.settings_path().read_text(), "{not json")


class RelayTest(Base):
    def run_hook(self, func, event, answer):
        """Runs a hook while a fake phone watches the inbox and answers."""
        result = {}

        def phone():
            for _ in range(200):
                agent.heartbeat_path().touch()
                items = agent.inbox_items()
                asks = [i for i in items if i["kind"] != "notice"]
                if asks:
                    result["request"] = asks[0]
                    agent.cmd_inbox_answer(asks[0]["id"], answer)
                    return
                time.sleep(0.02)

        agent.state_dir().mkdir(parents=True, exist_ok=True)
        agent.heartbeat_path().touch()
        t = threading.Thread(target=phone)
        t.start()
        result["out"] = func(self.a.cfg(), event)
        t.join()
        return result

    def watched(self):
        agent.state_dir().mkdir(parents=True, exist_ok=True)
        agent.heartbeat_path().touch()

    def test_a_question_stays_in_the_terminal_and_the_phone_hears(self):
        with self.a.use():
            self.watched()
            q = {
                "question": "Which database?",
                "header": "DB",
                "multiSelect": False,
                "options": [{"label": "Postgres", "description": ""}, {"label": "SQLite", "description": ""}],
            }
            cwd = str(self.a.home / "Work" / "app")
            event = {"session_id": "s1", "cwd": cwd, "tool_input": {"questions": [q]}}
            start = time.time()
            # Nothing comes back: Claude shows its choices at once.
            self.assertIsNone(agent.hook_ask(self.a.cfg(), event))
            self.assertLess(time.time() - start, 2)
            [n] = agent.inbox_items()
            self.assertEqual(n["kind"], "notice")
            self.assertEqual(n["title"], "app · Claude asks you")
            self.assertEqual(n["body"], "Which database?\n• Postgres\n• SQLite")
            self.assertEqual((n["type"], n["session_id"], n["agent"], n["cwd"]), ("question", "s1", "claude", "~/Work/app"))

    def test_a_permission_stays_in_the_terminal_and_the_phone_hears(self):
        with self.a.use():
            self.watched()
            event = {"session_id": "s2", "cwd": str(self.a.home), "tool_name": "Bash", "tool_input": {"command": "rm -rf build", "description": "clean"}}
            self.assertIsNone(agent.hook_permission(self.a.cfg(), event))
            [n] = agent.inbox_items()
            self.assertEqual((n["type"], n["body"]), ("permission", "clean\nBash: rm -rf build"))
            self.assertTrue(n["title"].endswith("Claude needs permission"))

    def test_claudes_own_notice_about_the_same_question_is_not_sent_again(self):
        with self.a.use():
            self.watched()
            q = {"question": "Go?", "options": [{"label": "Yes"}]}
            agent.hook_ask(self.a.cfg(), {"session_id": "s3", "cwd": "/tmp/x", "tool_input": {"questions": [q]}})
            self.assertTrue(agent.recently_finished("ask:s3", within=120))
            self.assertFalse(agent.recently_finished("s3"))

    def test_no_phone_means_the_terminal_asks(self):
        with self.a.use():
            event = {"tool_name": "Bash", "tool_input": {"command": "ls"}}
            self.assertIsNone(agent.hook_permission(self.a.cfg(), event))
            self.assertFalse(agent.inbox_dir().exists())

    def test_relay_off_never_asks_the_phone(self):
        with self.a.use():
            agent.state_dir().mkdir(parents=True)
            agent.heartbeat_path().touch()
            self.assertFalse(agent.relay_active(self.a.cfg(relay="off")))
            self.assertTrue(agent.relay_active(self.a.cfg(relay="always")))

    def test_the_phone_going_away_releases_the_hook(self):
        with self.a.use():
            agent.state_dir().mkdir(parents=True)
            agent.heartbeat_path().touch()
            os.utime(agent.heartbeat_path(), (time.time() - 30, time.time() - 30))
            with mock.patch.object(agent, "PHONE_FRESH", 30.5):
                start = time.time()
                out = agent.hook_permission(self.a.cfg(), {"tool_name": "Bash", "tool_input": {"command": "ls"}})
            self.assertIsNone(out)
            self.assertLess(time.time() - start, 3)

    def test_sudo_password_comes_from_the_phone(self):
        with self.a.use():

            def ask(cfg, _event):
                buf = io.StringIO()
                with redirect_stdout(buf):
                    code = agent.cmd_askpass(cfg, "[sudo] password:")
                return code, buf.getvalue()

            cfg_root = self.a.cfg(root=True)
            r = self.run_hook(lambda _c, e: ask(cfg_root, e), {}, {"password": "hunter2"})
            self.assertEqual(r["request"]["kind"], "sudo")
            self.assertNotIn("password", r["request"])
            self.assertEqual(r["out"], (0, "hunter2\n"))

    def test_root_off_refuses_askpass(self):
        with self.a.use():
            self.assertEqual(agent.cmd_askpass(self.a.cfg(root=False), "pw"), 1)

    def test_terminal_sudo_uses_the_phone_only_while_it_watches(self):
        with self.a.use():
            self.assertEqual(agent.cmd_askpass(self.a.cfg(root=False), "", ready=True), 1)
            self.assertEqual(agent.cmd_askpass(self.a.cfg(root=True), "", ready=True), 1)
            agent.state_dir().mkdir(parents=True, exist_ok=True)
            agent.heartbeat_path().touch()
            self.assertEqual(agent.cmd_askpass(self.a.cfg(root=True), "", ready=True), 0)
            self.assertEqual(agent.cmd_askpass(self.a.cfg(root=True, relay="off"), "", ready=True), 1)

    def test_root_adds_sudo_to_bashrc_and_takes_it_out(self):
        with self.a.use():
            mine = "# my settings\nalias ll='ls -l'\n"
            rc = self.a.write(".bashrc", mine)
            agent.update_shell_rc(True)
            agent.update_shell_rc(True)
            text = rc.read_text()
            self.assertTrue(text.startswith(mine))
            self.assertEqual(text.count(agent.SHELL_RC_START), 1)
            self.assertIn(str(agent.base_dir() / "bash_env"), text)
            agent.update_shell_rc(False)
            self.assertEqual(rc.read_text(), mine)
            # Nothing of ours: the file is left exactly as it was.
            rc.write_text("no newline at the end")
            agent.update_shell_rc(False)
            self.assertEqual(rc.read_text(), "no newline at the end")

    def test_uninstall_takes_sudo_out_of_bashrc(self):
        with self.a.use():
            rc = self.a.write(".bashrc", "export A=1\n")
            agent.install_claude_hooks(self.a.cfg(root=True))
            self.assertIn(agent.SHELL_RC_START, rc.read_text())
            agent.install_claude_hooks(self.a.cfg(root=False))
            self.assertEqual(rc.read_text(), "export A=1\n")
            agent.install_claude_hooks(self.a.cfg(root=True))
            agent.uninstall_claude_hooks()
            self.assertEqual(rc.read_text(), "export A=1\n")

    def test_sudo_in_a_shell_without_a_terminal_asks_the_phone(self):
        with self.a.use():
            agent.write_root_helpers()
            bin_dir = self.root / "bin"
            bin_dir.mkdir()
            fake = bin_dir / "sudo"
            fake.write_text('#!/bin/sh\necho "askpass=$SUDO_ASKPASS args=$*"\n')
            fake.chmod(0o755)
            env_file = agent.base_dir() / "bash_env"
            run = lambda cmd: subprocess.run(
                ["bash", "-c", f". {env_file}; {cmd}"],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                env={
                    **{k: v for k, v in os.environ.items() if k not in ("SUDO_ASKPASS", "BASH_ENV")},
                    "PATH": f"{bin_dir}:{os.environ['PATH']}",
                },
            ).stdout.strip()
            self.assertEqual(run("sudo pacman -Syu"), f"askpass={agent.base_dir() / 'askpass'} args=-A pacman -Syu")
            # A password piped in with -S is left alone.
            self.assertEqual(run("sudo -S true"), "askpass= args=-S true")

    def test_a_request_whose_asker_died_is_taken_away(self):
        with self.a.use():
            gone = subprocess.Popen(["true"])
            gone.wait()
            dead = agent.new_request(self.a.cfg(), "sudo", command="true")
            path = agent.inbox_dir() / f"{dead['id']}.json"
            path.write_text(json.dumps({**dead, "pid": gone.pid}))
            live = agent.new_request(self.a.cfg(), "sudo", command="ls")
            note = agent.new_request(self.a.cfg(), "notice", title="t", body="b")
            self.assertNotIn("pid", note)
            self.assertEqual({i["id"] for i in agent.inbox_items()}, {live["id"], note["id"]})
            self.assertFalse(path.exists())

    def test_askpass_stops_waiting_when_sudo_is_gone(self):
        with self.a.use():
            agent.state_dir().mkdir(parents=True, exist_ok=True)
            agent.heartbeat_path().touch()
            req = agent.new_request(self.a.cfg(), "sudo", command="true")
            started = time.time()
            self.assertIsNone(agent.wait_answer(self.a.cfg(), req["id"], alive=lambda: False))
            self.assertLess(time.time() - started, 1)
            self.assertEqual(agent.inbox_items(), [])

    def test_a_stopped_askpass_takes_its_request_away(self):
        with self.a.use():
            agent.state_dir().mkdir(parents=True, exist_ok=True)
            agent.heartbeat_path().touch()
            agent.save_config(self.a.cfg(root=True))
            proc = subprocess.Popen(
                [sys.executable, agent.__file__, "askpass", "pw"]
            )
            for _ in range(100):
                if agent.inbox_items():
                    break
                agent.heartbeat_path().touch()
                time.sleep(0.05)
            self.assertEqual(len(agent.inbox_items()), 1)
            proc.terminate()
            proc.wait(timeout=10)
            self.assertEqual(list(agent.inbox_dir().glob("*.json")), [])

    OMARCHY_SUDO = (
        "auth      [success=1 default=ignore] pam_exec.so quiet /usr/bin/omarchy-hw-laptop-closed\n"
        "auth      sufficient pam_fprintd.so\n"
        "#%PAM-1.0\n"
        "auth\t\tinclude\t\tsystem-auth\n"
        "account\t\tinclude\t\tsystem-auth\n"
    )

    def pam_env(self):
        pam = self.root / "pam.d-sudo"
        pam.write_text(self.OMARCHY_SUDO)
        check = self.root / "lib" / "phone-ready"
        return pam, check, mock.patch.dict(os.environ, {"MULTIPLEX_PAM_FILE": str(pam), "MULTIPLEX_PAM_CHECK": str(check)})

    def test_the_sudo_rule_skips_the_reader_and_comes_out_cleanly(self):
        pam, check, env = self.pam_env()
        with self.a.use(), env:
            self.assertFalse(agent.pam_installed())
            self.assertTrue(agent.pam_install()["root_pam"])
            agent.pam_install()
            lines = pam.read_text().splitlines()
            self.assertEqual(lines[0], f"auth      [success=2 default=ignore] pam_exec.so quiet {check}")
            self.assertEqual(pam.read_text().count(str(check)), 1)
            self.assertTrue(os.access(check, os.X_OK))
            self.assertTrue(agent.pam_installed())
            agent.pam_uninstall()
            self.assertEqual(pam.read_text(), self.OMARCHY_SUDO)
            self.assertFalse(check.exists())

    def test_the_phone_check_follows_root_and_the_phone(self):
        pam, check, env = self.pam_env()
        with self.a.use(), env:
            agent.pam_install()
            user = "anyone"
            # The check reads the real user's home from the system; point a
            # copy of it at this test's home instead.
            script = check.read_text().replace('home=$(getent passwd "$user" | cut -d: -f6)', f"home={self.a.home}")
            check.write_text(script)
            run = lambda: subprocess.run(["sh", str(check)], env={**os.environ, "PAM_USER": user}).returncode
            self.assertNotEqual(run(), 0)
            agent.save_config(self.a.cfg(root=True))
            self.assertNotEqual(run(), 0, "no phone watching")
            agent.state_dir().mkdir(parents=True, exist_ok=True)
            agent.heartbeat_path().touch()
            self.assertEqual(run(), 0)
            agent.save_config(self.a.cfg(root=True, relay="locked"))
            self.assertNotEqual(run(), 0)

    def test_enable_installs_through_sudo_with_the_phones_password(self):
        pam, check, env = self.pam_env()
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        log = self.root / "sudo.log"
        fake = bin_dir / "sudo"
        fake.write_text(
            "#!/bin/sh\nread -r pw\n"
            f'echo "$pw" > {log}\n'
            '[ "$pw" = "hunter2" ] || { echo "Sorry, try again." >&2; exit 1; }\n'
            'while [ "$1" != "--" ]; do shift; done; shift; exec "$@"\n'
        )
        fake.chmod(0o755)
        with self.a.use(), env, mock.patch.dict(os.environ, {"PATH": f"{bin_dir}:{os.environ['PATH']}"}):
            agent.agent_path().parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(agent.__file__, agent.agent_path())
            self.assertFalse(agent.pam_enable()["ok"], "no password given")
            agent.state_dir().mkdir(parents=True, exist_ok=True)
            agent.root_password_file().write_text("wrong\n")
            res = agent.pam_enable()
            self.assertFalse(res["ok"])
            self.assertIn("try again", res["error"])
            self.assertFalse(agent.root_password_file().exists(), "the password file never stays")
            agent.root_password_file().write_text("hunter2\n")
            self.assertEqual(agent.pam_enable(), {"ok": True, "root_pam": True})
            self.assertFalse(agent.root_password_file().exists())
            self.assertIn(str(check), pam.read_text())
            self.assertEqual(agent.cmd_status(self.a.cfg())["root_pam"], True)

    def test_answers_only_go_to_open_questions(self):
        with self.a.use():
            self.assertFalse(agent.cmd_inbox_answer("../../etc", {})["ok"])
            self.assertFalse(agent.cmd_inbox_answer("abcdef123456", {})["ok"])

    def test_inbox_wait_hands_notices_over_once(self):
        with self.a.use():
            agent.notice(self.a.cfg(), "Claude finished", "done")
            first = agent.cmd_inbox_wait(0)
            self.assertEqual([n["title"] for n in first["notices"]], ["Claude finished"])
            self.assertEqual(agent.cmd_inbox_wait(0)["notices"], [])
            self.assertTrue(agent.phone_watching())

    def test_orphan_answers_are_deleted(self):
        with self.a.use():
            agent.inbox_dir().mkdir(parents=True)
            stale = agent.inbox_dir() / "abc123.answer"
            stale.write_text('{"password": "x"}')
            old = time.time() - 120
            os.utime(stale, (old, old))
            fresh = agent.inbox_dir() / "def456.answer"
            fresh.write_text("{}")
            agent.cmd_inbox_wait(0)
            self.assertFalse(stale.exists())
            self.assertTrue(fresh.exists())

    def test_inbox_wait_holds_while_nothing_changed(self):
        with self.a.use():
            req = agent.new_request(self.a.cfg(), "permission", tool="Bash")
            start = time.time()
            self.assertEqual(len(agent.cmd_inbox_wait(5)["requests"]), 1)
            self.assertLess(time.time() - start, 1)
            start = time.time()
            agent.cmd_inbox_wait(0.6, frozenset({req["id"]}))
            self.assertGreaterEqual(time.time() - start, 0.5)


class HistoryTest(Base):
    def write(self, m: Machine, rel: str, text: str):
        p = m.claude / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)

    def hub_log(self) -> list[str]:
        proc = subprocess.run(
            ["git", "-C", str(self.hub), "log", "--format=%s", "memory"], capture_output=True, text=True, check=True
        )
        return proc.stdout.splitlines()

    def three_versions(self) -> list[dict]:
        """alpha writes v1, beta changes it to v2 and adds a skill, alpha adds notes."""
        self.write(self.a, "CLAUDE.md", "v1\n")
        self.assertTrue(self.a.sync()["ok"])
        self.assertTrue(self.b.sync()["ok"])
        self.write(self.b, "CLAUDE.md", "v2\n")
        self.write(self.b, "skills/x/SKILL.md", "skill")
        self.assertTrue(self.b.sync()["ok"])
        self.assertTrue(self.a.sync()["ok"])
        self.write(self.a, "commands/notes.md", "notes")
        self.assertTrue(self.a.sync()["ok"])
        with self.a.use():
            return agent.cmd_history(self.a.cfg())["versions"]

    def test_history_lists_versions_newest_first(self):
        versions = self.three_versions()
        self.assertEqual([v["machine"] for v in versions], ["alpha", "beta", "alpha"])
        self.assertEqual(versions[0]["files"], [{"path": "claude/commands/notes.md", "change": "A"}])
        self.assertEqual(
            sorted(versions[1]["files"], key=lambda f: f["path"]),
            [{"path": "claude/CLAUDE.md", "change": "M"}, {"path": "claude/skills/x/SKILL.md", "change": "A"}],
        )
        # README.md and .gitattributes are left out.
        self.assertEqual(versions[2]["files"], [{"path": "claude/CLAUDE.md", "change": "A"}])
        for v in versions:
            self.assertRegex(v["rev"], r"^[0-9a-f]{40}$")
            self.assertEqual(v["short"], v["rev"][:7])
            self.assertIsInstance(v["time"], int)
            self.assertEqual(v["message"], f"Memory from {v['machine']}")
        with self.a.use():
            self.assertEqual(len(agent.cmd_history(self.a.cfg(), limit=1)["versions"]), 1)

    def test_history_of_one_path(self):
        versions = self.three_versions()
        with self.a.use():
            only = agent.cmd_history(self.a.cfg(), path="claude/CLAUDE.md")["versions"]
        self.assertEqual([v["rev"] for v in only], [versions[1]["rev"], versions[2]["rev"]])

    def test_history_works_offline(self):
        versions = self.three_versions()
        with self.a.use():
            offline = agent.cmd_history(self.a.cfg(remote=str(self.root / "missing.git")))
        self.assertTrue(offline["ok"])
        self.assertEqual([v["rev"] for v in offline["versions"]], [v["rev"] for v in versions])

    def test_show_returns_old_text_and_diff(self):
        versions = self.three_versions()
        with self.a.use():
            old = agent.cmd_show(self.a.cfg(), versions[2]["short"], "claude/CLAUDE.md")
            self.assertEqual(old["text"], "v1\n")
            self.assertTrue(old["exists"])
            self.assertFalse(old["truncated"])
            self.assertEqual(old["rev"], versions[2]["rev"])
            self.assertIn("+v1", old["diff"])
            changed = agent.cmd_show(self.a.cfg(), versions[1]["rev"], "claude/CLAUDE.md")
            self.assertEqual(changed["text"], "v2\n")
            self.assertIn("-v1", changed["diff"])
            self.assertIn("+v2", changed["diff"])
            missing = agent.cmd_show(self.a.cfg(), versions[2]["rev"], "claude/commands/notes.md")
            self.assertEqual((missing["text"], missing["exists"]), ("", False))

    def test_restoring_one_file_reaches_the_other_machine(self):
        versions = self.three_versions()
        self.write(self.b, "CLAUDE.md", "v3\n")
        self.assertTrue(self.b.sync()["ok"])
        with self.a.use():
            res = agent.cmd_restore(self.a.cfg(), versions[2]["short"], "claude/CLAUDE.md")
            self.assertTrue(res["ok"], res)
            self.assertEqual(res["files"], 1)
            self.assertEqual(res["restored"], versions[2]["short"])
            newest = agent.cmd_history(self.a.cfg())["versions"][0]
        self.assertEqual(newest["rev"], res["rev"])
        self.assertEqual(newest["message"], f"Restored claude/CLAUDE.md to {versions[2]['short']} from alpha")
        self.assertEqual(newest["machine"], "alpha")
        self.assertEqual(self.hub_log()[0], newest["message"])
        self.assertEqual((self.a.claude / "CLAUDE.md").read_text(), "v1\n")
        self.assertTrue((self.a.claude / "skills/x/SKILL.md").exists())
        self.assertTrue(self.b.sync()["ok"])
        self.assertEqual((self.b.claude / "CLAUDE.md").read_text(), "v1\n")
        # A later sync does not undo it.
        self.assertTrue(self.a.sync()["ok"])
        self.assertEqual((self.a.claude / "CLAUDE.md").read_text(), "v1\n")

    def test_restoring_all_memory_removes_later_files(self):
        versions = self.three_versions()
        with self.a.use():
            res = agent.cmd_restore(self.a.cfg(), versions[2]["rev"])
        self.assertTrue(res["ok"], res)
        self.assertEqual(res["files"], 3)
        self.assertEqual(self.hub_log()[0], f"Restored memory to {versions[2]['short']} from alpha")
        self.assertEqual((self.a.claude / "CLAUDE.md").read_text(), "v1\n")
        self.assertFalse((self.a.claude / "skills/x/SKILL.md").exists())
        self.assertFalse((self.a.claude / "commands/notes.md").exists())
        self.assertTrue(self.b.sync()["ok"])
        self.assertEqual((self.b.claude / "CLAUDE.md").read_text(), "v1\n")
        self.assertFalse((self.b.claude / "skills/x/SKILL.md").exists())
        self.assertFalse((self.b.claude / "commands/notes.md").exists())

    def test_restore_without_a_change_makes_no_commit(self):
        versions = self.three_versions()
        before = self.hub_log()
        with self.a.use():
            res = agent.cmd_restore(self.a.cfg(), versions[1]["rev"], "claude/CLAUDE.md")
        self.assertTrue(res["ok"], res)
        self.assertEqual(res["files"], 0)
        self.assertEqual(self.hub_log(), before)

    def test_restore_refused_when_sync_is_off(self):
        versions = self.three_versions()
        with self.a.use():
            res = agent.cmd_restore(self.a.cfg(sync=False), versions[2]["rev"])
        self.assertEqual(res, {"ok": False, "error": "Memory sync is off on this computer; turn it on to restore."})

    def test_bad_versions_and_paths_are_refused(self):
        versions = self.three_versions()
        rev = versions[2]["rev"]
        bad_paths = (
            "claude/../../etc/passwd",
            "/etc/passwd",
            "-x",
            "--output=/tmp/x",
            "README.md",
            "claude/./CLAUDE.md",
            "claude/",
            "",
        )
        with self.a.use():
            cfg = self.a.cfg()
            for path in bad_paths:
                with self.assertRaises(agent.SyncError, msg=path):
                    agent.cmd_show(cfg, rev, path)
                with self.assertRaises(agent.SyncError, msg=path):
                    agent.cmd_restore(cfg, rev, path)
                with self.assertRaises(agent.SyncError, msg=path):
                    agent.cmd_history(cfg, path=path)
            for bad in ("HEAD", "main", "abc", "-1234567", rev.upper(), rev + "0", "deadbeefdeadbeef"):
                with self.assertRaises(agent.SyncError, msg=bad):
                    agent.cmd_show(cfg, bad, "claude/CLAUDE.md")
            # A commit that exists but is not part of the hub's history.
            agent.git(cfg, "commit", "-q", "--allow-empty", "-m", "stray")
            stray = agent.git(cfg, "rev-parse", "HEAD").stdout.strip()
            agent.git(cfg, "reset", "-q", "--hard", "HEAD~1")
            with self.assertRaises(agent.SyncError):
                agent.cmd_show(cfg, stray, "claude/CLAUDE.md")
            with self.assertRaises(agent.SyncError):
                agent.cmd_restore(cfg, stray)
        # Through the command line the error is JSON.
        with self.a.use(), mock.patch.object(agent, "load_config", lambda: self.a.cfg()):
            buf = io.StringIO()
            with redirect_stdout(buf):
                code = agent.main(["show", rev, "/etc/passwd"])
        self.assertEqual(code, 1)
        self.assertEqual(json.loads(buf.getvalue()), {"ok": False, "error": "bad path"})


class HubInitTest(Base):
    def test_hub_init_makes_a_bare_repo_and_a_git_only_key(self):
        with self.a.use():
            key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEx multiplex"
            res = agent.cmd_hub_init("~/mem.git", key)
            self.assertTrue(res["ok"], res)
            self.assertTrue((self.a.home / "mem.git" / "HEAD").exists())
            auth = (self.a.home / ".ssh" / "authorized_keys").read_text()
            self.assertIn("git-shell", auth)
            self.assertIn("restrict", auth)
            agent.cmd_hub_init("~/mem.git", key)
            self.assertEqual((self.a.home / ".ssh" / "authorized_keys").read_text(), auth)
            self.assertFalse(agent.cmd_hub_init("~/mem.git", "not a key\nssh-rsa x")["ok"])


class PhoneGraceTest(unittest.TestCase):
    def setUp(self):
        self.home = tempfile.TemporaryDirectory()
        self.env = mock.patch.dict(os.environ, {"HOME": self.home.name})
        self.env.start()

    def tearDown(self):
        self.env.stop()
        self.home.cleanup()

    def test_sudo_waits_for_a_phone_between_polls(self):
        cfg = {"relay": "always", "root": True}
        self.assertFalse(agent.phone_checks_in(cfg, grace=0.6))
        agent.heartbeat_path().parent.mkdir(parents=True, exist_ok=True)
        threading.Timer(0.3, agent.heartbeat_path().touch).start()
        self.assertTrue(agent.phone_checks_in(cfg, grace=5))

    def test_no_wait_when_the_relay_is_off(self):
        start = time.time()
        self.assertFalse(agent.phone_checks_in({"relay": "off"}, grace=5))
        self.assertLess(time.time() - start, 1)


class HostKeyTest(unittest.TestCase):
    def setUp(self):
        self.home = tempfile.TemporaryDirectory()
        self.env = mock.patch.dict(os.environ, {"HOME": self.home.name})
        self.env.start()

    def tearDown(self):
        self.env.stop()
        self.home.cleanup()

    def test_github_is_pinned_to_its_published_keys(self):
        cfg = {"remote": "git@github.com:me/memory.git", "key": "/k"}
        for _ in range(2):
            ssh = agent.git_env(cfg)["GIT_SSH_COMMAND"]
        self.assertIn("StrictHostKeyChecking=yes", ssh)
        lines = (agent.config_path().parent / "known_hosts").read_text().splitlines()
        self.assertEqual(lines, [f"github.com {k}" for k in agent.GITHUB_HOST_KEYS])

    def test_a_dead_link_ends_but_a_long_upload_does_not(self):
        ssh = agent.git_env({"remote": "git@github.com:me/memory.git", "key": "/k"})["GIT_SSH_COMMAND"]
        self.assertIn("ServerAliveInterval=15", ssh)
        self.assertIn("ServerAliveCountMax=4", ssh)
        self.assertGreaterEqual(agent.TRANSFER_TIMEOUT, 15 * 60)

    def test_a_server_is_trusted_on_first_contact(self):
        ssh = agent.git_env({"remote": "me@vps.example:~/multiplex-memory.git", "key": "/k"})["GIT_SSH_COMMAND"]
        self.assertIn("StrictHostKeyChecking=accept-new", ssh)
        self.assertFalse((agent.config_path().parent / "known_hosts").exists())
        self.assertFalse(agent.is_github("git@github.com.evil.example:me/x.git"))


BOTH = ["claude", "codex"]
SECRETS = ("auth.json", "oauth_creds.json", ".credentials.json", "google_accounts.json", "config.toml")


def block(text: str) -> str:
    return f"{agent.BLOCK_START}\n{text}{agent.BLOCK_END}\n"


class ToolsTest(Base):
    def fake_bin(self, *names: str) -> str:
        bin_dir = self.root / "bin"
        bin_dir.mkdir(exist_ok=True)
        for n in names:
            exe = bin_dir / n
            exe.write_text("#!/bin/sh\n")
            exe.chmod(0o755)
        return str(bin_dir)

    def test_tools_are_detected_from_path_and_their_folders(self):
        path = self.fake_bin("codex", "gemini")
        with self.a.use(), mock.patch.dict(os.environ, {"PATH": path}):
            self.a.codex.mkdir()
            # gemini is on PATH but was never used here; claude is always in.
            self.assertEqual(agent.default_tools(), ["claude", "codex"])
            listed = {t["id"]: t for t in agent.tools_list(self.a.cfg())}
        self.assertEqual(list(listed), ["claude", "codex", "gemini", "opencode", "qwen"])
        self.assertEqual(
            listed["codex"],
            {
                "id": "codex",
                "label": "Codex",
                "installed": True,
                "enabled": True,
                "memory": True,
                "sessions": True,
                "relay": True,
            },
        )
        self.assertEqual((listed["gemini"]["installed"], listed["gemini"]["enabled"]), (True, False))
        self.assertEqual((listed["gemini"]["sessions"], listed["gemini"]["relay"]), (False, False))
        self.assertFalse(listed["claude"]["installed"])
        self.assertTrue(listed["claude"]["enabled"])
        self.assertFalse(listed["opencode"]["installed"])

    def test_tools_can_be_turned_on_and_off(self):
        with self.a.use():
            cfg = self.a.cfg()
            res = agent.cmd_tools(cfg, ["gemini", "qwen"], ["claude"])
            self.assertTrue(res["ok"])
            self.assertEqual([t["id"] for t in res["tools"] if t["enabled"]], ["gemini", "qwen"])
            self.assertEqual(json.loads(agent.config_path().read_text())["tools"], ["gemini", "qwen"])
            res = agent.cmd_tools(agent.load_config(), ["claude"], ["qwen"])
            self.assertEqual([t["id"] for t in res["tools"] if t["enabled"]], ["claude", "gemini"])
            self.assertEqual(agent.cmd_tools(cfg, ["cursor"], []), {"ok": False, "error": "unknown tool cursor"})
            status = agent.cmd_status(agent.load_config())
            self.assertEqual(status["tools"], ["claude", "gemini"])
            self.assertEqual(status["config"]["tools"], ["claude", "gemini"])
            # Through the command line.
            buf = io.StringIO()
            with redirect_stdout(buf):
                self.assertEqual(agent.main(["tools", "--disable", "gemini"]), 0)
            out = json.loads(buf.getvalue())
            self.assertEqual([t["id"] for t in out["tools"] if t["enabled"]], ["claude"])

    def test_an_old_config_keeps_working(self):
        # No "tools" in the config, an old manifest (paths inside claude/),
        # old session records without "tool".
        self.a.write(".claude/CLAUDE.md", "rules\n")
        self.a.write(".claude/commands/old.md", "old")
        cfg = {k: v for k, v in self.a.cfg().items() if k != "tools"}
        with self.a.use():
            self.assertEqual([t.id for t in agent.enabled_tools(cfg)], ["claude"])
            self.assertTrue(agent.do_sync(cfg)["ok"])
            agent.manifest_path().write_text(json.dumps(["CLAUDE.md", "commands/old.md"]))
            (self.a.claude / "commands" / "old.md").unlink()
            self.assertTrue(agent.do_sync(cfg)["ok"])
            meta = {"id": "abcdef12-old", "machine": "x", "cwd": "~", "updated": 5, "title": "old"}
            agent.write_atomic(agent.repo_dir() / "sessions" / "abcdef12-old.json", json.dumps(meta))
            listed = agent.cmd_sessions_list(cfg, 10)["sessions"]
        self.assertEqual(self.hub_tree() - {"README.md", ".gitattributes"}, {"claude/CLAUDE.md"})
        self.assertEqual(listed[0]["tool"], "claude")

    def test_a_machine_without_a_tool_leaves_its_files_in_the_hub(self):
        # Like an agent from before tools existed: it only knows claude/.
        self.a.write(".codex/AGENTS.md", "codex rules\n")
        self.a.write(".claude/CLAUDE.md", "v1\n")
        self.assertTrue(self.a.sync(tools=BOTH)["ok"])
        self.b.write(".claude/CLAUDE.md", "v2\n")
        self.assertTrue(self.b.sync(tools=["claude"])["ok"])
        self.assertFalse((self.b.codex / "AGENTS.md").exists())
        self.assertIn("codex/AGENTS.md", self.hub_tree())
        self.assertTrue(self.a.sync(tools=BOTH)["ok"])
        self.assertEqual((self.a.codex / "AGENTS.md").read_text(), "codex rules\n")
        self.assertEqual((self.a.claude / "CLAUDE.md").read_text(), "v2\n")


class ToolSyncTest(Base):
    def test_codex_and_gemini_memory_travel_and_secrets_stay(self):
        a = self.a
        a.write(".codex/AGENTS.md", "codex rules\n")
        a.write(".codex/skills/deploy/SKILL.md", "deploy")
        a.write(".codex/skills/.system/imagegen/SKILL.md", "bundled")
        a.write(".codex/auth.json", '{"token": "fake"}')
        a.write(".codex/config.toml", "model = 'x'\n")
        a.write(".codex/history.jsonl", "{}\n")
        a.write(".codex/state_5.sqlite", "db")
        a.write(".codex/skills/deploy/.env", "KEY=fake")
        a.write(".gemini/GEMINI.md", "gemini rules\n")
        a.write(".gemini/oauth_creds.json", '{"refresh_token": "fake"}')
        a.write(".gemini/google_accounts.json", "{}")
        a.write(".gemini/settings.json", "{}")
        a.write(".claude/.credentials.json", "fake")
        tools = ["claude", "codex", "gemini"]
        self.assertTrue(a.sync(tools=tools)["ok"])
        tree = self.hub_tree()
        self.assertTrue({"codex/AGENTS.md", "codex/skills/deploy/SKILL.md", "gemini/GEMINI.md"} <= tree)
        for path in tree:
            name = path.rsplit("/", 1)[-1]
            self.assertNotIn(name, SECRETS + ("settings.json", "history.jsonl", ".env"), path)
            self.assertFalse(name.endswith(".sqlite"), path)
            self.assertNotIn("/.system/", path)
        self.assertTrue(self.b.sync(tools=tools)["ok"])
        self.assertEqual((self.b.codex / "AGENTS.md").read_text(), "codex rules\n")
        self.assertEqual((self.b.codex / "skills/deploy/SKILL.md").read_text(), "deploy")
        self.assertEqual((self.b.home / ".gemini/GEMINI.md").read_text(), "gemini rules\n")
        for p in self.b.home.rglob("*"):
            self.assertNotIn(p.name, SECRETS, p)
        # An edit and a delete on beta reach alpha.
        self.b.write(".codex/AGENTS.md", "codex rules\nmore\n")
        (self.b.codex / "skills/deploy/SKILL.md").unlink()
        self.assertTrue(self.b.sync(tools=tools)["ok"])
        self.assertTrue(a.sync(tools=tools)["ok"])
        self.assertEqual((a.codex / "AGENTS.md").read_text(), "codex rules\nmore\n")
        self.assertFalse((a.codex / "skills/deploy/SKILL.md").exists())
        self.assertTrue((a.codex / "auth.json").exists())

    def test_a_disabled_tool_is_not_touched(self):
        self.a.write(".codex/AGENTS.md", "codex rules\n")
        self.assertTrue(self.a.sync(tools=BOTH)["ok"])
        self.b.write(".codex/AGENTS.md", "beta's own\n")
        self.assertTrue(self.b.sync(tools=["claude"])["ok"])
        self.assertEqual((self.b.codex / "AGENTS.md").read_text(), "beta's own\n")
        self.assertEqual(self.hub_text("codex/AGENTS.md"), "codex rules\n")


class SharedMemoryTest(Base):
    def setUp(self):
        super().setUp()
        for m in (self.a, self.b):
            m.claude.mkdir(parents=True)
            m.codex.mkdir()
        self.a.write(".claude/CLAUDE.md", "alpha claude\n")
        self.a.write(".codex/AGENTS.md", "codex rules\n")

    def start_shared(self):
        """alpha starts shared memory by writing the block in its CLAUDE.md."""
        self.a.write(".claude/CLAUDE.md", "alpha claude\n\n" + block("use tabs\n"))
        self.assertTrue(self.a.sync(tools=BOTH)["ok"])
        self.assertTrue(self.b.sync(tools=BOTH)["ok"])

    def test_no_shared_memory_adds_no_block(self):
        self.assertTrue(self.a.sync(tools=BOTH)["ok"])
        self.assertEqual((self.a.claude / "CLAUDE.md").read_text(), "alpha claude\n")
        self.assertEqual((self.a.codex / "AGENTS.md").read_text(), "codex rules\n")

    def test_the_block_is_mirrored_into_every_tool(self):
        self.start_shared()
        self.assertEqual(self.hub_text("shared/MEMORY.md"), "use tabs\n")
        # In the hub the tool's own file is without the block.
        self.assertEqual(self.hub_text("claude/CLAUDE.md"), "alpha claude\n")
        self.assertEqual((self.a.codex / "AGENTS.md").read_text(), "codex rules\n\n" + block("use tabs\n"))
        self.assertEqual((self.b.claude / "CLAUDE.md").read_text(), "alpha claude\n\n" + block("use tabs\n"))
        # beta had no AGENTS.md of its own: the hub's, plus the block.
        self.assertEqual((self.b.codex / "AGENTS.md").read_text(), "codex rules\n\n" + block("use tabs\n"))
        # Stable: another round changes nothing.
        before = self.hub_tree(), self.hub_text("claude/CLAUDE.md")
        self.assertEqual(self.a.sync(tools=BOTH)["pushed"], 0)
        self.assertEqual((self.hub_tree(), self.hub_text("claude/CLAUDE.md")), before)

    def test_an_edit_in_any_tool_flows_back(self):
        self.start_shared()
        text = (self.b.codex / "AGENTS.md").read_text().replace("use tabs\n", "use tabs\nno emojis\n")
        (self.b.codex / "AGENTS.md").write_text(text)
        self.assertTrue(self.b.sync(tools=BOTH)["ok"])
        self.assertEqual(self.hub_text("shared/MEMORY.md"), "use tabs\nno emojis\n")
        self.assertEqual((self.b.claude / "CLAUDE.md").read_text(), "alpha claude\n\n" + block("use tabs\nno emojis\n"))
        self.assertTrue(self.a.sync(tools=BOTH)["ok"])
        self.assertEqual((self.a.claude / "CLAUDE.md").read_text(), "alpha claude\n\n" + block("use tabs\nno emojis\n"))

    def test_the_most_recently_changed_copy_wins(self):
        self.start_shared()
        claude_md, agents_md = self.a.claude / "CLAUDE.md", self.a.codex / "AGENTS.md"
        claude_md.write_text("alpha claude\n\n" + block("from claude\n"))
        agents_md.write_text("codex rules\n\n" + block("from codex\n"))
        now = time.time()
        os.utime(claude_md, (now - 100, now - 100))
        os.utime(agents_md, (now, now))
        self.assertTrue(self.a.sync(tools=BOTH)["ok"])
        self.assertEqual(self.hub_text("shared/MEMORY.md"), "from codex\n")
        self.assertEqual(claude_md.read_text(), "alpha claude\n\n" + block("from codex\n"))

    def test_text_outside_the_block_is_left_alone(self):
        self.start_shared()
        p = self.b.claude / "CLAUDE.md"
        p.write_text("top\n\n" + block("use tabs\n") + "\nbottom\n")
        self.assertTrue(self.b.sync(tools=BOTH)["ok"])
        self.assertEqual(self.hub_text("claude/CLAUDE.md"), "top\n\nbottom\n")
        # The shared text changes elsewhere: the block changes in place.
        a_md = self.a.codex / "AGENTS.md"
        a_md.write_text(a_md.read_text().replace("use tabs", "use spaces"))
        self.assertTrue(self.a.sync(tools=BOTH)["ok"])
        self.assertTrue(self.b.sync(tools=BOTH)["ok"])
        self.assertEqual(p.read_text(), "top\n\n" + block("use spaces\n") + "\nbottom\n")

    def test_turning_a_tool_off_removes_its_block(self):
        self.start_shared()
        with self.b.use():
            self.b.write(".codex/AGENTS.md", "beta codex\n\n" + block("use tabs\n"))
            agent.cmd_tools(self.b.cfg(tools=BOTH), [], ["codex"])
            self.assertEqual((self.b.codex / "AGENTS.md").read_text(), "beta codex\n")
        with self.a.use():
            # A file that held nothing but the block goes away with it.
            (self.a.codex / "AGENTS.md").write_text(block("use tabs\n"))
            agent.cmd_tools(self.a.cfg(tools=BOTH), [], ["codex"])
            self.assertFalse((self.a.codex / "AGENTS.md").exists())

    def test_emptying_the_block_ends_shared_memory(self):
        self.start_shared()
        (self.a.claude / "CLAUDE.md").write_text("alpha claude\n\n" + block(""))
        self.assertTrue(self.a.sync(tools=BOTH)["ok"])
        self.assertNotIn("shared/MEMORY.md", self.hub_tree())
        self.assertEqual((self.a.claude / "CLAUDE.md").read_text(), "alpha claude\n")
        self.assertEqual((self.a.codex / "AGENTS.md").read_text(), "codex rules\n")


class ToolHistoryTest(Base):
    def test_history_show_and_restore_of_a_codex_file(self):
        self.a.write(".codex/AGENTS.md", "v1\n")
        self.assertTrue(self.a.sync(tools=BOTH)["ok"])
        self.a.write(".codex/AGENTS.md", "v2\n")
        self.assertTrue(self.a.sync(tools=BOTH)["ok"])
        with self.a.use():
            cfg = self.a.cfg(tools=BOTH)
            versions = agent.cmd_history(cfg, path="codex/AGENTS.md")["versions"]
            self.assertEqual(len(versions), 2)
            self.assertEqual(agent.cmd_show(cfg, versions[1]["rev"], "codex/AGENTS.md")["text"], "v1\n")
            res = agent.cmd_restore(cfg, versions[1]["short"], "codex/AGENTS.md")
            self.assertTrue(res["ok"], res)
            self.assertEqual(res["files"], 1)
            self.assertEqual((self.a.codex / "AGENTS.md").read_text(), "v1\n")
            # A tool that is off here is not something to read or restore.
            with self.assertRaises(agent.SyncError):
                agent.cmd_show(self.a.cfg(tools=["claude"]), versions[1]["rev"], "codex/AGENTS.md")
            with self.assertRaises(agent.SyncError):
                agent.cmd_history(cfg, path="cursor/AGENTS.md")
        self.assertEqual(self.hub_text("codex/AGENTS.md"), "v1\n")
        self.assertTrue(self.b.sync(tools=BOTH)["ok"])
        self.assertEqual((self.b.codex / "AGENTS.md").read_text(), "v1\n")

    def test_shared_memory_has_history(self):
        self.a.write(".claude/CLAUDE.md", block("one\n"))
        self.assertTrue(self.a.sync(tools=BOTH)["ok"])
        with self.a.use():
            versions = agent.cmd_history(self.a.cfg(tools=BOTH), path="shared/MEMORY.md")["versions"]
        self.assertEqual(versions[0]["files"], [{"path": "shared/MEMORY.md", "change": "A"}])


class CodexSessionsTest(Base):
    SID = "01a25222-2dcb-7082-a615-928b9c509de6"

    def rollout(self, m: Machine) -> Path:
        lines = [
            {
                "type": "session_meta",
                "payload": {
                    "id": self.SID,
                    "cwd": str(m.home / "Work/app"),
                    "git": {"branch": "feat/y", "repository_url": "git@github.com:me/app.git"},
                },
            },
            {"type": "response_item", "payload": {"type": "message", "role": "user", "content": []}},
            {"type": "event_msg", "payload": {"type": "user_message", "message": "make the build faster"}},
        ]
        return m.write(
            f".codex/sessions/2026/12/08/rollout-2026-12-08T01-11-41-{self.SID}.jsonl",
            "".join(json.dumps(x) + "\n" for x in lines),
        )

    def test_a_codex_session_is_resumed_on_another_machine(self):
        self.rollout(self.a)
        with self.a.use():
            listed = agent.cmd_sessions_list(self.a.cfg(tools=BOTH), 10)["sessions"]
        self.assertEqual(
            {k: listed[0][k] for k in ("id", "tool", "title", "branch", "cwd", "remote")},
            {
                "id": self.SID,
                "tool": "codex",
                "title": "make the build faster",
                "branch": "feat/y",
                "cwd": "~/Work/app",
                "remote": "git@github.com:me/app.git",
            },
        )
        self.assertTrue(self.a.sync(tools=BOTH)["ok"])
        meta = json.loads(self.hub_text(f"sessions/{self.SID}.json"))
        self.assertEqual((meta["tool"], meta["machine"]), ("codex", "alpha"))
        # beta does not even sync Codex: the hub still has the session.
        self.assertTrue(self.b.sync(tools=["claude"])["ok"])
        with self.b.use():
            cfg = self.b.cfg(tools=["claude"])
            listed = agent.cmd_sessions_list(cfg, 10)["sessions"]
            self.assertEqual([(s["id"], s["tool"]) for s in listed], [(self.SID, "codex")])
            prepared = agent.cmd_sessions_prepare(cfg, self.SID)
        self.assertTrue(prepared["ok"], prepared)
        self.assertEqual(prepared["tool"], "codex")
        self.assertEqual(prepared["cwd"], str(self.b.home / "Work/app"))
        self.assertTrue(prepared["command"].endswith(f"codex resume {self.SID}"))
        self.assertIn("git clone git@github.com:me/app.git", prepared["command"])
        self.assertTrue(any(self.b.codex.glob(f"sessions/2026/12/08/*{self.SID}.jsonl")))

    def test_claude_sessions_say_their_tool(self):
        proj = self.a.project("Work/app")
        proj.mkdir(parents=True)
        (proj / "5f2a9c1e-aaaa.jsonl").write_text(json.dumps({"type": "user", "message": {"content": "hi"}}) + "\n")
        with self.a.use():
            listed = agent.cmd_sessions_list(self.a.cfg(), 10)["sessions"]
        self.assertEqual((listed[0]["tool"], listed[0]["project"]), ("claude", "~-Work-app"))


class CodexNotifyTest(Base):
    def test_notify_is_added_once_and_removed_cleanly(self):
        with self.a.use():
            mine = '[mcp_servers.x]\ncommand = "x"\n'
            cfg_file = self.a.write(".codex/config.toml", mine)
            self.assertTrue(agent.set_codex_notify(True))
            self.assertTrue(agent.set_codex_notify(True))
            text = cfg_file.read_text()
            self.assertEqual(text.count("notify ="), 1)
            self.assertTrue(text.startswith("notify = ["))
            self.assertTrue(text.endswith(mine))
            self.assertTrue(agent.codex_notify_installed())
            agent.uninstall_hooks()
            self.assertEqual(cfg_file.read_text(), mine)

    def test_a_notify_of_the_user_is_kept(self):
        with self.a.use():
            theirs = 'notify = ["notify-send"]\n'
            cfg_file = self.a.write(".codex/config.toml", theirs)
            self.assertFalse(agent.set_codex_notify(True))
            self.assertEqual(cfg_file.read_text(), theirs)
            # No Codex here: nothing is created.
            with mock.patch.dict(os.environ, {"CODEX_HOME": str(self.root / "none")}):
                self.assertFalse(agent.set_codex_notify(True))
            self.assertFalse((self.root / "none").exists())

    def test_setup_follows_the_enabled_tools(self):
        with self.a.use():
            self.a.codex.mkdir()
            res = agent.install_hooks(self.a.cfg(tools=["codex"]))
            self.assertTrue(res["codex_notify"])
            self.assertFalse(agent.hooks_installed())
            agent.install_hooks(self.a.cfg(tools=["claude"]))
            self.assertTrue(agent.hooks_installed())
            self.assertFalse(agent.codex_notify_installed())

    def test_codex_finishing_tells_the_phone(self):
        with self.a.use():
            event = {
                "type": "agent-turn-complete",
                "thread-id": "t1",
                "turn-id": "u1",
                "cwd": str(self.a.home / "Work"),
                "input-messages": ["go"],
                "last-assistant-message": "All tests pass.",
            }
            with mock.patch.object(agent, "load_config", lambda: self.a.cfg(sync=False)):
                self.assertEqual(agent.main(["codex-notify", json.dumps(event)]), 0)
                self.assertEqual(agent.main(["codex-notify", "not json"]), 0)
            notices = agent.cmd_inbox_wait(0)["notices"]
        self.assertEqual(len(notices), 1)
        n = notices[0]
        self.assertEqual((n["title"], n["body"], n["agent"]), ("Work · Codex finished", "All tests pass.", "codex"))
        self.assertEqual((n["session_id"], n["cwd"], n["project"], n["type"], n["machine"]), ("t1", "~/Work", "Work", "finished", "alpha"))

    def claude_stop(self, reply: str, sid: str = "s1", **cfg) -> None:
        event = {"session_id": sid, "cwd": str(self.a.home / "Work" / "app"), "last_assistant_message": reply}
        with mock.patch.object(agent, "load_config", lambda: self.a.cfg(**cfg)), mock.patch.object(agent, "read_stdin_json", lambda: event):
            self.assertEqual(agent.main(["hook", "stop"]), 0)

    def test_a_finished_reply_keeps_its_lines_and_names_the_project(self):
        reply = "Done. Two things:\n\n- Over USB: fine.\n- Through Multiplex: live.\n\n\n\nThat is all."
        with self.a.use():
            self.claude_stop(reply, sync=False)
            n = agent.cmd_inbox_wait(0)["notices"][0]
        self.assertEqual(n["title"], "app · Claude finished")
        self.assertEqual(n["body"], "Done. Two things:\n\n- Over USB: fine.\n- Through Multiplex: live.\n\nThat is all.")

    def test_a_long_reply_is_cut_at_a_line_or_word(self):
        reply = ("word " * 120 + "\n") * 5
        clipped = agent.clip(reply, agent.FINISHED_CHARS)
        self.assertLessEqual(len(clipped), agent.FINISHED_CHARS)
        self.assertTrue(clipped.endswith("…"))
        self.assertTrue(clipped[:-1].endswith("word"))

    def test_waiting_for_input_right_after_finished_is_not_sent_again(self):
        with self.a.use():
            self.claude_stop("All done.", sync=False)
            idle = {"session_id": "s1", "notification_type": "idle_prompt", "message": "Claude is waiting for your input"}
            other = {**idle, "session_id": "s2"}
            for event in (idle, other):
                with mock.patch.object(agent, "load_config", lambda: self.a.cfg(sync=False)), mock.patch.object(agent, "read_stdin_json", lambda e=event: e):
                    agent.main(["hook", "notify"])
            notices = agent.cmd_inbox_wait(0)["notices"]
        self.assertEqual([n.get("session_id") for n in notices if n.get("type") == "idle_prompt"], ["s2"])

    def test_the_phone_hears_before_the_backup_runs(self):
        order = []
        with self.a.use(), mock.patch.object(agent, "do_sync", lambda *a, **k: order.append("sync")), mock.patch.object(
            agent, "notice", lambda *a, **k: order.append("notice")
        ):
            self.claude_stop("Done.", sync=True)
        self.assertEqual(order, ["notice", "sync"])


class StatusTest(Base):
    def test_last_sync_is_null_until_a_sync_and_errors_are_reported(self):
        with self.a.use():
            status = agent.cmd_status(self.a.cfg())
            self.assertIsNone(status["last_sync"])
            self.assertIsNone(status["last_sync_error"])
            before = int(time.time())
            self.assertTrue(self.a.sync()["ok"])
            status = agent.cmd_status(self.a.cfg())
            self.assertGreaterEqual(status["last_sync"], before)
            self.assertIsNone(status["last_sync_error"])
            self.assertFalse(agent.do_sync(self.a.cfg(remote=str(self.root / "missing.git")))["ok"])
            status = agent.cmd_status(self.a.cfg())
            self.assertIn("missing.git", status["last_sync_error"])
            self.assertGreaterEqual(status["last_sync"], before)  # the last good one is kept
            self.assertFalse(status["config"]["tmux"])


def run_main(*argv, stdin: bytes = b"") -> tuple[int, dict]:
    buf = io.StringIO()
    fake_in = io.TextIOWrapper(io.BytesIO(stdin), encoding="utf-8")
    with redirect_stdout(buf), mock.patch.object(sys, "stdin", fake_in):
        code = agent.main(list(argv))
    return code, json.loads(buf.getvalue())


class SharedCommandTest(Base):
    def test_shared_memory_is_read_and_replaced_from_the_phone(self):
        with self.a.use(), mock.patch.object(agent, "load_config", lambda: self.a.cfg()):
            self.a.write(".claude/CLAUDE.md", "mine\n")
            self.assertEqual(run_main("shared", "get"), (0, {"ok": True, "text": ""}))
            code, res = run_main("shared", "set", stdin='Use tabs.\nNo "emoji" ✓\n'.encode())
            self.assertEqual(code, 0, res)
            self.assertRegex(res["rev"], r"^[0-9a-f]{40}$")
            self.assertEqual(run_main("shared", "get")[1]["text"], 'Use tabs.\nNo "emoji" ✓\n')
            self.assertEqual((self.a.claude / "CLAUDE.md").read_text(), "mine\n\n" + block('Use tabs.\nNo "emoji" ✓\n'))
        self.assertEqual(self.hub_text("shared/MEMORY.md"), 'Use tabs.\nNo "emoji" ✓\n')
        log = subprocess.run(
            ["git", "-C", str(self.hub), "log", "-1", "--format=%s", "memory"], capture_output=True, text=True
        )
        self.assertEqual(log.stdout.strip(), "Shared memory from alpha")
        self.assertTrue(self.b.sync()["ok"])
        self.assertIn('No "emoji" ✓', (self.b.claude / "CLAUDE.md").read_text())
        # Emptying it ends shared memory everywhere.
        with self.a.use(), mock.patch.object(agent, "load_config", lambda: self.a.cfg()):
            self.assertEqual(run_main("shared", "set", stdin=b"\n")[0], 0)
            self.assertEqual((self.a.claude / "CLAUDE.md").read_text(), "mine\n")
        self.assertNotIn("shared/MEMORY.md", self.hub_tree())

    def test_shared_set_is_refused_when_sync_is_off_or_the_text_is_bad(self):
        with self.a.use(), mock.patch.object(agent, "load_config", lambda: self.a.cfg(sync=False)):
            code, res = run_main("shared", "set", stdin=b"x")
            self.assertEqual(code, 1)
            self.assertEqual(
                res, {"ok": False, "error": "Memory sync is off on this computer; turn it on to edit shared memory."}
            )
        with self.a.use(), mock.patch.object(agent, "load_config", lambda: self.a.cfg()):
            self.assertIn("too long", run_main("shared", "set", stdin=b"x" * (256 * 1024 + 1))[1]["error"])
            self.assertIn("UTF-8", run_main("shared", "set", stdin=b"\xff\xfe")[1]["error"])
        self.assertEqual(self.hub_tree(), set())


class SyncCommandFileTest(Base):
    def path(self, m: Machine) -> Path:
        return m.claude / "commands" / "sync-memory.md"

    def test_installed_for_claude_not_synced_and_removed(self):
        with self.a.use():
            res = agent.install_hooks(self.a.cfg(tools=["claude", "codex"]))
            self.assertTrue(res["sync_command"])
            text = self.path(self.a).read_text()
            self.assertTrue(text.startswith("---\ndescription: "))
            self.assertIn(agent.COMMAND_TAG, text)
            self.assertIn(f"{agent.agent_path()} sync", text)
            self.assertIn(f"allowed-tools: Bash({agent.agent_path()} sync)", text)
            # Codex has no custom prompts to put one in.
            self.assertFalse((self.a.codex / "prompts").exists())
            self.a.write(".claude/commands/deploy.md", "deploy it")
            self.assertTrue(self.a.sync()["ok"])
        # Each machine writes its own: ours never goes through the hub.
        self.assertIn("claude/commands/deploy.md", self.hub_tree())
        self.assertNotIn("claude/commands/sync-memory.md", self.hub_tree())
        with self.a.use():
            agent.cmd_tools(self.a.cfg(), [], ["claude"])
            self.assertFalse(self.path(self.a).exists())
            agent.install_hooks(self.a.cfg(tools=["claude"]))
            self.assertTrue(self.path(self.a).exists())
            agent.uninstall_hooks()
            self.assertFalse(self.path(self.a).exists())
            self.assertTrue((self.a.claude / "commands" / "deploy.md").exists())

    def test_a_users_own_file_is_never_replaced_or_removed(self):
        with self.a.use():
            mine = self.a.write(".claude/commands/sync-memory.md", "my own sync\n")
            res = agent.install_hooks(self.a.cfg(tools=["claude"]))
            self.assertFalse(res["sync_command"])
            self.assertEqual(mine.read_text(), "my own sync\n")
            agent.uninstall_hooks()
            self.assertEqual(mine.read_text(), "my own sync\n")
            self.assertTrue(self.a.sync()["ok"])
        self.assertIn("claude/commands/sync-memory.md", self.hub_tree())  # theirs syncs like any file


class RcBlockTest(Base):
    def test_block_is_added_once_and_removed_leaving_other_text(self):
        bashrc = "# my bashrc\nalias ll='ls -l'\n"
        zshrc = "export A=1\n"
        with self.a.use(), mock.patch.dict(os.environ, {"PATH": self.fake_bins("claude", "codex")}):
            self.a.write(".bashrc", bashrc)
            self.a.write("dotfiles/zshrc", zshrc)
            (self.a.home / ".zshrc").symlink_to(self.a.home / "dotfiles" / "zshrc")
            cfg = self.a.cfg(tools=["claude", "codex", "gemini"])
            res = agent.cmd_tmux(cfg, True)
            self.assertEqual(res["rc_files"], [str(self.a.home / ".bashrc"), str(self.a.home / ".zshrc")])
            self.assertFalse(res["tmux_missing"])
            self.assertTrue(json.loads(agent.config_path().read_text())["tmux"])
            first = (self.a.home / ".bashrc").read_text()
            agent.cmd_tmux(cfg, True)
            agent.apply_tmux(cfg)
            text = (self.a.home / ".bashrc").read_text()
            self.assertEqual(text, first)
            self.assertEqual(text.count(agent.RC_START), 1)
            self.assertTrue(text.startswith(bashrc))
            self.assertIn("function claude {", text)
            self.assertIn("function codex {", text)
            self.assertNotIn("function gemini", text)  # not installed
            self.assertTrue((self.a.home / ".zshrc").is_symlink())
            self.assertIn(agent.RC_START, (self.a.home / "dotfiles" / "zshrc").read_text())
            conf = agent.tmux_conf_path().read_text()
            self.assertIn("set -g status off", conf)
            self.assertIn("set -g mouse on", conf)
            self.assertFalse((self.a.home / ".profile").exists())
            # Text the user adds after the block stays where it is.
            (self.a.home / ".bashrc").write_text(text + "export AFTER=1\n")
            self.assertEqual(agent.cmd_tmux(cfg, None)["rc_files"][0], str(self.a.home / ".bashrc"))
            res = agent.cmd_tmux(cfg, False)
            self.assertEqual(res["rc_files"], [])
            self.assertEqual((self.a.home / ".bashrc").read_text(), bashrc + "export AFTER=1\n")
            self.assertEqual((self.a.home / "dotfiles" / "zshrc").read_text(), zshrc)
            self.assertTrue((self.a.home / ".zshrc").is_symlink())
            # Uninstall removes it too.
            agent.cmd_tmux(cfg, True)
            agent.uninstall_hooks()
            self.assertEqual((self.a.home / ".bashrc").read_text(), bashrc + "export AFTER=1\n")

    def fake_bins(self, *names: str) -> str:
        bin_dir = self.root / "bin"
        bin_dir.mkdir(exist_ok=True)
        for n in names:
            exe = bin_dir / n
            exe.write_text("#!/bin/sh\n")
            exe.chmod(0o755)
        return f"{bin_dir}:{os.environ.get('PATH', '')}"


# A stand-in for an AI tool: prints `args`, whether it runs in tmux, and exits 3.
FAKE_TOOL = """#!/usr/bin/env python3
import json, os, sys, time
with open(os.environ["FAKE_OUT"], "a") as f:
    f.write(json.dumps({"args": sys.argv[1:], "tmux": os.environ.get("TMUX", "")}) + "\\n")
time.sleep(float(os.environ.get("FAKE_SLEEP", "0")))
sys.exit(3)
"""


class ShellFunctionTest(Base):
    def setUp(self):
        super().setUp()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        (self.bin / "claude").write_text(FAKE_TOOL)
        (self.bin / "claude").chmod(0o755)
        self.out = self.root / "tool.out"
        self.env = {
            "HOME": str(self.a.home),
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "FAKE_OUT": str(self.out),
            "TMUX_TMPDIR": str(self.root),
        }
        with self.a.use(), mock.patch.dict(os.environ, {"PATH": self.env["PATH"]}):
            self.a.write(".bashrc", "# mine\n")
            agent.cmd_tmux(self.a.cfg(tools=["claude"]), True)
        self.rc = self.a.home / ".bashrc"

    def calls(self) -> list[dict]:
        return [json.loads(line) for line in self.out.read_text().splitlines()] if self.out.exists() else []

    def test_runs_the_real_tool_directly_outside_an_interactive_terminal(self):
        script = f"source {self.rc}; claude 'a b' '$(touch PWNED)' '`id`'; echo \"rc=$?\""
        for extra in ({}, {"TMUX": "/x/sock,1,0"}, {"MULTIPLEX_NO_TMUX": "1"}):
            proc = subprocess.run(
                ["bash", "--norc", "--noprofile", "-c", script],
                env={**os.environ, **self.env, **extra},
                cwd=self.root,
                capture_output=True,
                text=True,
                timeout=20,
            )
            self.assertIn("rc=3", proc.stdout, proc.stderr)
        self.assertEqual([c["args"] for c in self.calls()], [["a b", "$(touch PWNED)", "`id`"]] * 3)
        self.assertFalse((self.root / "PWNED").exists())
        # Help and print mode never go through tmux, even interactively.
        self.assertIn("command claude", self.rc.read_text())

    @unittest.skipUnless(shutil.which("tmux"), "tmux is not installed")
    def test_an_interactive_shell_runs_the_tool_in_tmux_and_keeps_its_exit_code(self):
        sock = str(self.root / "outer.sock")
        rc_file = self.root / "rc.txt"
        env = {**self.env, "FAKE_SLEEP": "1"}
        shell = ["env", "-u", "TMUX", "-u", "TMUX_PANE", *(f"{k}={v}" for k, v in env.items())]
        shell += ["bash", "--norc", "--noprofile", "-i"]
        try:
            subprocess.run(
                ["tmux", "-S", sock, "-f", "/dev/null", "new-session", "-d", "-x", "100", "-y", "30", "--"] + shell,
                check=True,
                cwd=self.root,
            )
            line = f"source {self.rc}; claude 'a b' '$(touch PWNED)'; echo \"rc=$?\" > {rc_file}"
            subprocess.run(["tmux", "-S", sock, "send-keys", "-l", line], check=True)
            subprocess.run(["tmux", "-S", sock, "send-keys", "Enter"], check=True)
            wait_for(lambda: rc_file.exists() and rc_file.read_text().strip(), 20)
            self.assertEqual(rc_file.read_text().strip(), "rc=3")
            calls = self.calls()
            self.assertEqual(len(calls), 1)
            self.assertEqual(calls[0]["args"], ["a b", "$(touch PWNED)"])
            # It ran on our own tmux server, in a session of its own.
            self.assertTrue(calls[0]["tmux"].split(",")[0].endswith("/multiplex"), calls[0])
            self.assertFalse((self.root / "PWNED").exists())

            # Inside tmux already, the tool runs right there.
            subprocess.run(
                [
                    "tmux",
                    "-S",
                    sock,
                    "new-window",
                    "-d",
                    "-t",
                    "0:",
                    "--",
                    "env",
                    *(f"{k}={v}" for k, v in env.items()),
                    "bash",
                    "--norc",
                    "--noprofile",
                    "-i",
                ],
                check=True,
            )
            rc_file.unlink()
            line = f'source {self.rc}; claude x; echo "rc=$?" > {rc_file}'
            subprocess.run(["tmux", "-S", sock, "send-keys", "-t", ":1", "-l", line], check=True)
            subprocess.run(["tmux", "-S", sock, "send-keys", "-t", ":1", "Enter"], check=True)
            wait_for(lambda: rc_file.exists() and rc_file.read_text().strip(), 20)
            self.assertEqual(rc_file.read_text().strip(), "rc=3")
            self.assertTrue(self.calls()[1]["tmux"].startswith(sock + ","), self.calls()[1])
        finally:
            kill_tmux(["-S", sock])
            kill_tmux(["-S", str(self.root / f"tmux-{os.getuid()}" / "multiplex")])


def wait_for(cond, timeout: float = 10):
    deadline = time.time() + timeout
    while time.time() < deadline:
        value = cond()
        if value:
            return value
        time.sleep(0.05)
    raise AssertionError("timed out waiting")


def kill_tmux(where: list[str]) -> None:
    subprocess.run(["tmux", *where, "kill-server"], capture_output=True)


# A stand-in for Claude Code or Codex in a pane: a raw-mode line editor with
# bracketed paste that calls the agent's hooks the way the real tool does and
# writes every submitted message to a file.
FAKE_AI = r"""
import codecs, json, os, subprocess, sys, tty
out, agent, tool = sys.argv[1:4]
cwd = os.getcwd()

def run(*args, payload=None):
    subprocess.run([sys.executable, agent, *args], input=json.dumps(payload or {}), text=True, capture_output=True)

if tool == "claude":
    run("hook", "session-start", payload={"session_id": "s-1", "cwd": cwd})
else:
    run("live-register", "codex")
tty.setraw(0)

def say(text):
    os.write(1, text.replace("\n", "\r\n").encode())

say("\x1b[?2004hfake> ")
dec = codecs.getincrementaldecoder("utf-8")()
raw, buf, pasting = "", "", False
while True:
    data = os.read(0, 4096)
    if not data:
        break
    raw += dec.decode(data)
    while raw:
        if raw.startswith("\x1b[200~"):
            pasting, raw = True, raw[6:]
            continue
        if raw.startswith("\x1b[201~"):
            pasting, raw = False, raw[6:]
            continue
        if raw[0] == "\x1b" and len(raw) < 6:
            break
        c, raw = raw[0], raw[1:]
        if c == "\x03":
            sys.exit(0)
        if pasting:
            buf += "\n" if c == "\r" else c
        elif c in "\r\n":
            if tool == "claude":
                run("hook", "prompt", payload={"session_id": "s-1", "cwd": cwd})
            with open(out, "a") as f:
                f.write(json.dumps(buf) + "\n")
            say("\nyou said: " + buf + "\nfake> ")
            reply = "echo: " + buf
            if tool == "claude":
                run("hook", "stop", payload={"session_id": "s-1", "cwd": cwd, "last_assistant_message": reply})
            else:
                event = {"type": "agent-turn-complete", "thread-id": "t-1", "cwd": cwd, "last-assistant-message": reply}
                run("codex-notify", json.dumps(event))
            buf = ""
        else:
            buf += c
"""


@unittest.skipUnless(shutil.which("tmux"), "tmux is not installed")
class LiveTmuxTest(Base):
    """A real tmux server on a private socket with fake AI tools in panes."""

    def setUp(self):
        super().setUp()
        self.sock = str(self.root / "test.sock")
        self.fake = self.root / "fake_ai.py"
        self.fake.write_text(FAKE_AI)
        self.work = self.root / "work"
        self.work.mkdir()
        self.a.write(".config/multiplex/agent.json", json.dumps({"sync": False, "relay": "off", "tmux": True}))
        self.use = self.a.use()
        self.use.start()

    def tearDown(self):
        # Before the temporary folder (and the socket in it) goes.
        kill_tmux(["-S", self.sock])
        self.use.stop()
        super().tearDown()

    def start(self, tool: str, name: str) -> tuple[dict, Path]:
        """Starts a fake `tool` in a new session; when it exits, the pane
        runs `sleep` instead. Returns its live entry and its output file."""
        out = self.root / f"{name}.out"
        script = f'{sys.executable} "$0" "$1" "$2" "$3"; exec sleep 600'
        cmd = ["env", f"HOME={self.a.home}", "sh", "-c", script, str(self.fake), str(out), agent.__file__, tool]
        subprocess.run(
            ["tmux", "-S", self.sock, "-f", "/dev/null", "new-session", "-d", "-s", name, "-c", str(self.work)]
            + ["-x", "120", "-y", "40", "--", *cmd],
            check=True,
            cwd=self.work,
        )
        pane = subprocess.run(
            ["tmux", "-S", self.sock, "display", "-p", "-t", f"={name}:", "#{pane_id}"],
            capture_output=True,
            text=True,
            check=True,
        ).stdout.strip()
        key = agent.live_key(self.sock, pane)

        def ready():
            return next((s for s in agent.cmd_live()["sessions"] if s["key"] == key and s["state"] == "waiting"), None)

        return wait_for(ready), out

    def entry(self, key: str) -> dict:
        return next(s for s in agent.cmd_live()["sessions"] if s["key"] == key)

    def sent(self, out: Path, n: int) -> list[str]:
        wait_for(lambda: out.exists() and len(out.read_text().splitlines()) >= n)
        return [json.loads(line) for line in out.read_text().splitlines()]

    def test_send_types_the_exact_text_and_never_runs_it(self):
        live, out = self.start("claude", "ai")
        self.assertEqual(live["tool"], "claude")
        self.assertEqual((live["turn"], live["session_id"], live["cwd"]), (0, "s-1", str(self.work)))
        self.assertEqual(live["attach"], f"tmux -S {self.sock} attach -t ai")
        text = "first line\nsays \"hi\" and 'bye'\n$(touch PWNED) `touch PWNED2` $HOME \\n\tend ✓"
        proc = subprocess.run(
            [sys.executable, agent.__file__, "send", live["key"], "--turn", "0"],
            input=(text + "\n").encode(),
            capture_output=True,
            env={**os.environ, "HOME": str(self.a.home)},
        )
        self.assertEqual(json.loads(proc.stdout), {"ok": True, "turn": 1}, proc.stderr)
        self.assertEqual(self.sent(out, 1), [text])
        after = wait_for(lambda: (e := self.entry(live["key"]))["state"] == "waiting" and e)
        self.assertEqual(after["turn"], 1)  # the prompt hook did not count it twice
        self.assertEqual(after["last_reply"], "echo: " + text)
        self.assertFalse((self.work / "PWNED").exists())
        self.assertFalse((self.work / "PWNED2").exists())
        # A second message.
        self.assertEqual(agent.cmd_send(live["key"], 1, "again"), {"ok": True, "turn": 2})
        self.assertEqual(self.sent(out, 2)[1], "again")
        # The phone's read-only view.
        wait_for(lambda: "you said: again" in agent.cmd_screen(live["key"])["text"])
        screen = agent.cmd_screen(live["key"], lines=200)
        self.assertTrue(screen["ok"])
        self.assertIn("you said: first line", screen["text"])
        self.assertIn("fake> ", screen["text"])
        # Typed at the terminal: the turn moves on, so the phone's view is stale.
        wait_for(lambda: self.entry(live["key"])["state"] == "waiting")
        subprocess.run(["tmux", "-S", self.sock, "send-keys", "-t", live_pane(self, live), "-l", "local"], check=True)
        subprocess.run(["tmux", "-S", self.sock, "send-keys", "-t", live_pane(self, live), "Enter"], check=True)
        self.assertEqual(self.sent(out, 3)[2], "local")
        wait_for(lambda: self.entry(live["key"])["turn"] == 3 and self.entry(live["key"])["state"] == "waiting")
        self.assertEqual(
            agent.cmd_send(live["key"], 2, "late"),
            {"ok": False, "error": "The AI has moved on since you looked; check it again."},
        )

    def test_send_is_refused_while_working_or_asking(self):
        live, out = self.start("claude", "ai")
        pane_env = {"TMUX": f"{self.sock},1,0", "TMUX_PANE": live_pane(self, live)}
        # The hook, as Claude runs it.
        stdin = io.StringIO(json.dumps({"session_id": "s-1"}))
        with mock.patch.dict(os.environ, pane_env), mock.patch.object(sys, "stdin", stdin):
            self.assertEqual(agent.main(["hook", "prompt"]), 0)
        e = self.entry(live["key"])
        self.assertEqual((e["state"], e["turn"]), ("working", 1))
        self.assertEqual(
            agent.cmd_send(live["key"], 1, "x")["error"], "The AI is still working; wait until it finishes."
        )
        with mock.patch.dict(os.environ, pane_env):
            agent.live_event("claude", "asking")
            self.assertEqual(self.entry(live["key"])["state"], "asking")
            agent.live_event("claude", "idle")  # a question stays open
            self.assertEqual(
                agent.cmd_send(live["key"], 1, "x")["error"], "The AI is asking something; answer it first."
            )
            agent.live_event("claude", "answered")
            self.assertEqual(self.entry(live["key"])["state"], "working")
            agent.live_event("claude", "stop", last_reply="done " * 1000)
        e = self.entry(live["key"])
        self.assertEqual((e["state"], e["turn"], len(e["last_reply"])), ("waiting", 1, 2000))
        self.assertEqual(agent.cmd_send(live["key"], 1, "\n"), {"ok": False, "error": "There is nothing to send."})
        self.assertEqual(agent.cmd_send(live["key"], 1, "go\n"), {"ok": True, "turn": 2})
        self.assertEqual(self.sent(out, 1), ["go"])
        self.assertEqual(agent.cmd_send("../x", 1, "go"), {"ok": False, "error": "bad key"})

    def test_hooks_keep_no_registry_with_tmux_off(self):
        live, _ = self.start("claude", "ai")
        pane_env = {"TMUX": f"{self.sock},1,0", "TMUX_PANE": live_pane(self, live)}
        stdin = io.StringIO(json.dumps({"session_id": "s-1"}))
        off = self.a.cfg(sync=False, relay="off", tmux=False)
        with (
            mock.patch.dict(os.environ, pane_env),
            mock.patch.object(sys, "stdin", stdin),
            mock.patch.object(agent, "load_config", lambda: off),
        ):
            self.assertEqual(agent.main(["hook", "prompt"]), 0)
        self.assertEqual((self.entry(live["key"])["state"], self.entry(live["key"])["turn"]), ("waiting", 0))

    def test_a_tool_that_exited_or_a_dead_pane_is_pruned(self):
        live, out = self.start("claude", "ai")
        other, _ = self.start("claude", "other")
        self.assertEqual({s["key"] for s in agent.cmd_live()["sessions"]}, {live["key"], other["key"]})
        # The tool exits; the pane lives on running something else.
        subprocess.run(["tmux", "-S", self.sock, "send-keys", "-t", live_pane(self, live), "C-c"], check=True)
        wait_for(lambda: "sleep" in pane_command(self, live))
        self.assertEqual(agent.cmd_send(live["key"], 0, "x"), {"ok": False, "error": "That AI session has ended."})
        self.assertFalse(agent.live_file(live["key"]).exists())
        # The pane itself is gone.
        subprocess.run(["tmux", "-S", self.sock, "kill-session", "-t", "=other"], check=True)
        self.assertEqual(agent.cmd_screen(other["key"]), {"ok": False, "error": "That AI session has ended."})
        self.assertFalse(agent.live_file(other["key"]).exists())
        self.assertEqual(agent.cmd_live(), {"ok": True, "sessions": []})

    def test_codex_registers_at_launch_and_its_notify_ends_the_turn(self):
        live, out = self.start("codex", "cx")
        self.assertEqual((live["tool"], live["turn"]), ("codex", 0))
        code, res = run_main("send", live["key"], "--turn", "0", stdin=b"hello codex\n")
        self.assertEqual((code, res), (0, {"ok": True, "turn": 1}))
        self.assertEqual(self.sent(out, 1), ["hello codex"])
        e = wait_for(lambda: (e := self.entry(live["key"]))["state"] == "waiting" and e)
        self.assertEqual((e["turn"], e["session_id"], e["last_reply"]), (1, "t-1", "echo: hello codex"))
        code, res = run_main("screen", live["key"], "--lines", "10")
        self.assertEqual(code, 0)
        self.assertIn("you said: hello codex", res["text"])
        code, res = run_main("live")
        self.assertEqual([s["tool"] for s in res["sessions"]], ["codex"])


def live_pane(test: LiveTmuxTest, live: dict) -> str:
    return json.loads(agent.live_file(live["key"]).read_text())["pane"]


def pane_command(test: LiveTmuxTest, live: dict) -> str:
    return subprocess.run(
        ["tmux", "-S", test.sock, "display", "-p", "-t", live_pane(test, live), "#{pane_current_command}"],
        capture_output=True,
        text=True,
    ).stdout


if __name__ == "__main__":
    unittest.main()
