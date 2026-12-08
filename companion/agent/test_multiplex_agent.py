"""Tests for multiplex-agent: two fake machines share a local bare repository
as the hub. Run with: python3 -m unittest discover companion/agent"""

import io
import json
import os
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
        subprocess.run(["git", "init", "-q", "--bare", "-b", "main", str(self.hub)], check=True)
        self.a = Machine(self.root, "alpha", str(self.hub))
        self.b = Machine(self.root, "beta", str(self.hub))
        os.environ.pop("CLAUDE_CONFIG_DIR", None)

    def hub_tree(self) -> set[str]:
        """Every file in the hub's main branch."""
        proc = subprocess.run(
            ["git", "-C", str(self.hub), "ls-tree", "-r", "--name-only", "main"], capture_output=True, text=True
        )
        return set(proc.stdout.split())

    def hub_text(self, path: str) -> str:
        return subprocess.run(
            ["git", "-C", str(self.hub), "show", f"main:{path}"], capture_output=True, text=True, check=True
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

    def test_sync_off_does_nothing(self):
        self.a.claude.mkdir(parents=True)
        (self.a.claude / "CLAUDE.md").write_text("x")
        self.assertEqual(self.a.sync(sync=False)["skipped"], "sync is off")
        self.assertEqual(
            subprocess.run(
                ["git", "-C", str(self.hub), "rev-parse", "-q", "--verify", "main"], capture_output=True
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

    def test_a_question_is_answered_from_the_phone(self):
        with self.a.use():
            q = {
                "question": "Which database?",
                "header": "DB",
                "multiSelect": False,
                "options": [{"label": "Postgres", "description": ""}, {"label": "SQLite", "description": ""}],
            }
            event = {"session_id": "s1", "cwd": str(self.a.home), "tool_input": {"questions": [q]}}
            r = self.run_hook(agent.hook_ask, event, {"answers": {"Which database?": "SQLite"}})
            self.assertEqual(r["request"]["questions"][0]["question"], "Which database?")
            out = r["out"]["hookSpecificOutput"]
            self.assertEqual(out["permissionDecision"], "allow")
            self.assertEqual(out["updatedInput"]["answers"], {"Which database?": "SQLite"})
            self.assertEqual(out["updatedInput"]["questions"], [q])
            self.assertEqual(list(agent.inbox_dir().iterdir()), [])

    def test_a_permission_is_denied_from_the_phone(self):
        with self.a.use():
            event = {"tool_name": "Bash", "tool_input": {"command": "rm -rf build", "description": "clean"}}
            r = self.run_hook(agent.hook_permission, event, {"behavior": "deny", "message": "not now"})
            self.assertEqual(r["request"]["detail"], "rm -rf build")
            decision = r["out"]["hookSpecificOutput"]["decision"]
            self.assertEqual(decision, {"behavior": "deny", "message": "not now", "interrupt": False})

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
            ["git", "-C", str(self.hub), "log", "--format=%s", "main"], capture_output=True, text=True, check=True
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
        self.assertEqual((n["title"], n["body"], n["agent"]), ("Codex finished on alpha", "All tests pass.", "codex"))
        self.assertEqual((n["session_id"], n["cwd"]), ("t1", "~/Work"))


if __name__ == "__main__":
    unittest.main()
