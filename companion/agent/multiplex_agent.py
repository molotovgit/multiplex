#!/usr/bin/env python3
"""multiplex-agent: the Multiplex companion on a computer that runs AI coding tools.

The Multiplex phone app installs this file over SSH on every machine the user
adds. It does four jobs, all driven by the phone or by the tools' own hooks:

* Memory sync. The memory of every enabled AI tool (Claude Code, Codex,
  Gemini CLI, opencode, Qwen Code; see TOOLS) and, if wanted, session
  transcripts are kept in a private git "hub" (a GitHub repository or a bare
  repository on the user's VPS), each tool under its own folder. One shared
  memory (shared/MEMORY.md) is mirrored into every tool's global instruction
  file. Every machine pulls when a session starts and pushes when one stops,
  so any machine continues with the same memory. Project folders are stored
  with the home folder written as "~", so /home/amir/Work/app on one machine
  and /root/Work/app on another share one memory.
* Relay. When Claude asks a question (AskUserQuestion), wants a permission, or
  sudo wants the root password, the request is put in an inbox the phone
  watches. The phone answers (after a fingerprint for root) and the hook hands
  the answer back to Claude. With no phone watching, nothing changes: Claude
  asks in the terminal as usual. Codex has no such hooks; its turn-complete
  `notify` tells the phone when it finished (and pushes the memory).
* Continue work. Lists the sessions of every machine and prepares one so
  the tool that ran it (`claude --resume`, `codex resume`) carries on here.
* Omarchy desktop actions (lock, theme, clipboard, screenshot, volume, media,
  notifications, start the agent with a prompt).

Only the Python standard library is used. Output for the phone is JSON.
"""

from __future__ import annotations

import argparse
import contextlib
import fcntl
import glob
import json
import os
import posixpath
import re
import shlex
import shutil
import socket
import subprocess
import sys
import time
import uuid
from collections.abc import Callable
from dataclasses import dataclass
from fnmatch import fnmatchcase
from pathlib import Path

VERSION = "1.1.0"

# ---------------------------------------------------------------------------
# Paths


def home() -> Path:
    return Path(os.environ.get("HOME") or os.path.expanduser("~"))


def base_dir() -> Path:
    return home() / ".local" / "share" / "multiplex"


def repo_dir() -> Path:
    return base_dir() / "memory"


def state_dir() -> Path:
    return home() / ".local" / "state" / "multiplex"


def inbox_dir() -> Path:
    return state_dir() / "inbox"


def config_path() -> Path:
    return home() / ".config" / "multiplex" / "agent.json"


def agent_path() -> Path:
    return base_dir() / "multiplex-agent"


# ---------------------------------------------------------------------------
# Config

DEFAULTS = {
    "machine": "",
    "remote": "",
    "key": "",
    "sync": True,
    "sessions": True,
    "days": 30,
    "relay": "always",  # always | locked | off
    "root": False,
    "wait": 540,
}

RELAY_MODES = ("always", "locked", "off")


def load_config() -> dict:
    cfg = dict(DEFAULTS)
    with contextlib.suppress(OSError, ValueError):
        cfg.update(json.loads(config_path().read_text()))
    if not cfg["machine"]:
        cfg["machine"] = socket.gethostname()
    return cfg


def save_config(cfg: dict) -> None:
    path = config_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    write_atomic(path, json.dumps(cfg, indent=2) + "\n", mode=0o600)


def write_atomic(path: Path, text: str, mode: int = 0o644) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    with os.fdopen(fd, "w") as f:
        f.write(text)
    os.replace(tmp, path)


def out(obj) -> None:
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


# ---------------------------------------------------------------------------
# Portable project names
#
# Claude keeps per-project data in ~/.claude/projects/<cwd with every
# non-alphanumeric character turned into "-">. In the hub the part that is the
# home folder is written "~", so the same project on two machines with
# different home folders meets in one place.


def encode_path(path: str) -> str:
    return re.sub(r"[^A-Za-z0-9]", "-", path)


def portable_project(name: str, home_path: str | None = None) -> str:
    prefix = encode_path(home_path if home_path is not None else str(home()))
    if name == prefix:
        return "~"
    if name.startswith(prefix + "-"):
        return "~" + name[len(prefix) :]
    return name


def local_project(name: str, home_path: str | None = None) -> str:
    if name == "~" or name.startswith("~-"):
        return encode_path(home_path if home_path is not None else str(home())) + name[1:]
    return name


def portable_path(path: str, home_path: str | None = None) -> str:
    h = home_path if home_path is not None else str(home())
    if path == h:
        return "~"
    if path.startswith(h.rstrip("/") + "/"):
        return "~/" + path[len(h.rstrip("/")) + 1 :]
    return path


def local_path(path: str, home_path: str | None = None) -> str:
    h = home_path if home_path is not None else str(home())
    if path == "~":
        return h
    if path.startswith("~/"):
        return h.rstrip("/") + "/" + path[2:]
    return path


# ---------------------------------------------------------------------------
# AI coding tools
#
# Every tool the companion knows is one row of TOOLS: where it keeps its
# files, which of them are memory (synced through the hub under "<id>/"),
# which are never synced, its global instruction file (which carries the
# shared memory block), and, only where verified against the real tool, how
# its sessions are resumed and how it reaches the phone.

# Never synced, wherever they are: credentials, tokens, databases, logs.
COMMON_NEVER = (
    ".git",
    ".DS_Store",
    ".env",
    "*.sqlite",
    "*.sqlite-*",
    "*.db",
    "*.log",
    "auth.json",
    ".credentials.json",
    "oauth_creds.json",
)
UUID_RE = r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"


def read_transcript(path: Path) -> dict:
    """Claude Code: folder, branch and title of a projects/*/<id>.jsonl."""
    info = {"cwd": "", "branch": "", "title": "", "remote": ""}
    with contextlib.suppress(OSError), path.open(errors="replace") as f:
        for line in f:
            try:
                entry = json.loads(line)
            except ValueError:
                continue
            if not isinstance(entry, dict):
                continue
            info["cwd"] = info["cwd"] or entry.get("cwd", "")
            info["branch"] = entry.get("gitBranch") or info["branch"]
            if entry.get("type") == "summary" and entry.get("summary"):
                info["title"] = entry["summary"]
            if not info["title"] and entry.get("type") == "user":
                msg = entry.get("message", {})
                content = msg.get("content") if isinstance(msg, dict) else ""
                if isinstance(content, list):
                    content = " ".join(
                        c.get("text", "") for c in content if isinstance(c, dict) and c.get("type") == "text"
                    )
                if isinstance(content, str) and content.strip() and not content.lstrip().startswith("<"):
                    info["title"] = short(content, 90)
    return info


def read_codex_session(path: Path) -> dict:
    """Codex: a sessions/YYYY/MM/DD/rollout-*-<id>.jsonl starts with a
    session_meta line (id, cwd, git); the user's words are user_message
    events."""
    info = {"cwd": "", "branch": "", "title": "", "remote": ""}
    with contextlib.suppress(OSError), path.open(errors="replace") as f:
        for line in f:
            try:
                entry = json.loads(line)
            except ValueError:
                continue
            payload = entry.get("payload") if isinstance(entry, dict) else None
            if not isinstance(payload, dict):
                continue
            if entry.get("type") == "session_meta":
                info["cwd"] = payload.get("cwd") or ""
                git_info = payload.get("git") if isinstance(payload.get("git"), dict) else {}
                info["branch"] = git_info.get("branch") or ""
                info["remote"] = git_info.get("repository_url") or ""
            elif entry.get("type") == "event_msg" and payload.get("type") == "user_message":
                text = payload.get("message")
                if isinstance(text, str) and text.strip():
                    info["title"] = short(text, 90)
                    break
    return info


@dataclass(frozen=True)
class Tool:
    id: str
    label: str
    binaries: tuple[str, ...]  # any of these on PATH means installed
    home: str  # its folder, relative to the home folder
    instructions: str  # global instruction file in its folder (carries the shared memory)
    memory: tuple[str, ...]  # globs in its folder; a folder means everything in it
    never: tuple[str, ...] = ()  # names never synced, on top of COMMON_NEVER
    home_env: str = ""  # variable that moves its folder
    transcripts: str = ""  # glob of session files, when a session can be resumed elsewhere
    session_id: str = r".+"  # the session id at the end of a session file's name
    reader: Callable[[Path], dict] | None = None  # cwd, branch, title, remote of a session file
    resume: str = ""  # command that continues a session; {id} is quoted
    relay: str = ""  # "hooks": Claude Code hooks; "notify": Codex's turn-complete notify
    portable_projects: bool = False  # its projects/<encoded cwd> names carry the home folder

    def dir(self) -> Path:
        custom = os.environ.get(self.home_env) if self.home_env else ""
        return Path(custom) if custom else home() / self.home

    def skipped(self, rel: str) -> bool:
        return any(fnmatchcase(part, pat) for part in rel.split("/") for pat in COMMON_NEVER + self.never)

    def installed(self) -> bool:
        local_bin = home() / ".local" / "bin"
        return any(shutil.which(b) or (local_bin / b).exists() for b in self.binaries)


TOOLS: dict[str, Tool] = {
    t.id: t
    for t in (
        Tool(
            "claude",
            "Claude Code",
            ("claude",),
            ".claude",
            "CLAUDE.md",
            memory=(
                "CLAUDE.md",
                "keybindings.json",
                "skills",
                "commands",
                "agents",
                "rules",
                "output-styles",
                "agent-memory",
                "workflows",
                "themes",
                "projects/*/memory",
            ),
            never=("settings.json", "settings.local.json"),
            home_env="CLAUDE_CONFIG_DIR",
            transcripts="projects/*/*.jsonl",
            reader=read_transcript,
            resume="claude --resume {id}",
            relay="hooks",
            portable_projects=True,
        ),
        Tool(
            "codex",
            "Codex",
            ("codex",),
            ".codex",
            "AGENTS.md",
            memory=("AGENTS.md", "skills"),
            # .system: the skills Codex installs itself.
            never=(".system", "config.toml", "history.jsonl", "installation_id"),
            home_env="CODEX_HOME",
            transcripts="sessions/*/*/*/rollout-*.jsonl",
            session_id=UUID_RE,
            reader=read_codex_session,
            resume="codex resume {id}",
            relay="notify",
        ),
        Tool(
            "gemini",
            "Gemini CLI",
            ("gemini",),
            ".gemini",
            "GEMINI.md",
            memory=("GEMINI.md",),
            never=("settings.json", "google_accounts.json", "installation_id", "tmp"),
        ),
        Tool(
            "opencode",
            "opencode",
            ("opencode",),
            ".config/opencode",
            "AGENTS.md",
            memory=("AGENTS.md",),
            never=("opencode.json", "cli.json"),
        ),
        Tool(
            "qwen",
            "Qwen Code",
            ("qwen",),
            ".qwen",
            "QWEN.md",
            memory=("QWEN.md",),
            never=("settings.json", "installation_id", "tmp"),
        ),
    )
}


def default_tools() -> list[str]:
    """Without a choice in the config: Claude Code (as always) and every other
    tool that is installed and has been used here."""
    return [t.id for t in TOOLS.values() if t.id == "claude" or (t.installed() and t.dir().is_dir())]


def enabled_tools(cfg: dict) -> list[Tool]:
    chosen = cfg.get("tools")
    ids = chosen if isinstance(chosen, list) else default_tools()
    return [t for t in TOOLS.values() if t.id in ids]


def claude_dir() -> Path:
    return TOOLS["claude"].dir()


# ---------------------------------------------------------------------------
# What is synced
#
# A file's path in the hub is "<tool id>/<its path in the tool's folder>",
# with Claude's project folder names made portable. Sessions metadata lives
# in sessions/ and the shared memory in shared/MEMORY.md.

SHARED_FILE = "shared/MEMORY.md"


def glob_match(rel: str, pattern: str) -> bool:
    parts, pats = rel.split("/"), pattern.split("/")
    return len(parts) == len(pats) and all(map(fnmatchcase, parts, pats))


def to_hub(tool: Tool, rel: str) -> str:
    parts = rel.split("/")
    if tool.portable_projects and parts[0] == "projects" and len(parts) > 1:
        parts[1] = portable_project(parts[1])
    return tool.id + "/" + "/".join(parts)


def split_hub(path: str) -> tuple[Tool, str] | None:
    head, _, rel = path.partition("/")
    tool = TOOLS.get(head)
    return (tool, rel) if tool and rel else None


def hub_to_local(path: str) -> Path:
    tool, rel = split_hub(path)
    parts = rel.split("/")
    if tool.portable_projects and parts[0] == "projects" and len(parts) > 1:
        parts[1] = local_project(parts[1])
    return tool.dir().joinpath(*parts)


def is_session_file(path: str) -> bool:
    found = split_hub(path)
    return bool(found and found[0].transcripts and glob_match(found[1], found[0].transcripts))


def is_instructions(path: str) -> bool:
    found = split_hub(path)
    return bool(found and found[1] == found[0].instructions)


def session_id_of(tool: Tool, path: Path) -> str:
    m = re.search(f"({tool.session_id})$", path.stem)
    return m.group(1) if m else ""


def local_files(cfg: dict) -> dict[str, Path]:
    """Synced files on this machine, keyed by their path in the hub. An
    instruction file holding nothing but the shared memory block is left out."""
    found: dict[str, Path] = {}
    cutoff = time.time() - int(cfg.get("days", 30)) * 86400

    def add(tool: Tool, root: Path, p: Path) -> None:
        rel = str(p.relative_to(root)).replace(os.sep, "/")
        if tool.skipped(rel):
            return
        if rel == tool.instructions and not split_block(file_text(p))[0]:
            return
        found[to_hub(tool, rel)] = p

    for tool in enabled_tools(cfg):
        root = tool.dir()
        if not root.is_dir():
            continue
        for pattern in tool.memory:
            for base in sorted(root.glob(pattern)):
                if base.is_file():
                    add(tool, root, base)
                    continue
                for dirpath, dirnames, filenames in os.walk(base):
                    dirnames[:] = [d for d in dirnames if not tool.skipped(d)]
                    for fn in filenames:
                        p = Path(dirpath) / fn
                        if not p.is_symlink() and p.is_file():
                            add(tool, root, p)
        if cfg.get("sessions") and tool.transcripts:
            for t in root.glob(tool.transcripts):
                if t.is_file() and t.stat().st_mtime >= cutoff:
                    add(tool, root, t)
    return found


def wanted_locally(path: str, cfg: dict) -> bool:
    return bool(cfg.get("sessions")) or not is_session_file(path)


# ---------------------------------------------------------------------------
# Shared memory: shared/MEMORY.md in the hub, mirrored into every enabled
# tool's global instruction file between two markers. Only the block is
# ours; the rest of the file is the tool's own memory and syncs (without the
# block) under the tool's folder.

BLOCK_START = "<!-- multiplex:shared:start -->"
BLOCK_END = "<!-- multiplex:shared:end -->"
BLOCK_RE = re.compile(rf"(?ms)^{re.escape(BLOCK_START)}[ \t]*\n(.*?)^{re.escape(BLOCK_END)}[ \t]*(?:\n|\Z)")


def file_text(p: Path) -> str:
    data = file_bytes(p)
    return data.decode(errors="replace") if data is not None else ""


def norm_text(text: str) -> str:
    """Text as it is kept: no blank lines around it, one newline at the end."""
    text = text.strip("\n")
    return text + "\n" if text.strip() else ""


def split_block(text: str) -> tuple[str, str | None]:
    """(the file without the block, the block's text or None)."""
    m = BLOCK_RE.search(text)
    if not m:
        return text, None
    before, after = text[: m.start()].rstrip("\n"), text[m.end() :].lstrip("\n")
    outside = "\n\n".join(p for p in (before, after) if p)
    if outside and not outside.endswith("\n"):
        outside += "\n"
    return outside, norm_text(m.group(1))


def with_block(outside: str, shared: str) -> str:
    block = f"{BLOCK_START}\n{shared}{BLOCK_END}\n"
    return outside.rstrip("\n") + "\n\n" + block if outside.strip() else block


def write_instructions(dst: Path, outside: str, shared: str) -> bool:
    """Makes `dst` hold `outside` plus, when there is shared memory, the
    block. A block already in the file stays where it is unless the rest of
    the file changed. Returns whether the file changed."""
    current = file_text(dst) if dst.exists() else None
    cur_out, cur_in = split_block(current or "")
    if not shared:
        new = outside
    elif cur_in is not None and cur_out == outside:
        m = BLOCK_RE.search(current)
        new = current[: m.start()] + f"{BLOCK_START}\n{shared}{BLOCK_END}\n" + current[m.end() :]
    else:
        new = with_block(outside, shared)
    if new == (current or ""):
        return False
    if not new:
        dst.unlink()
        return True
    dst.parent.mkdir(parents=True, exist_ok=True)
    tmp = dst.with_name(f".{dst.name}.mx.tmp")
    tmp.write_text(new)
    os.replace(tmp, dst)
    return True


def shared_state_path() -> Path:
    return state_dir() / "shared.json"


def last_shared() -> str | None:
    """The shared memory as last written into the blocks here."""
    with contextlib.suppress(OSError, ValueError):
        return json.loads(shared_state_path().read_text())["text"]
    return None


def edited_shared(cfg: dict) -> str | None:
    """A block edited here since the last sync: its text, or None. When
    several tools' blocks were edited, the most recently changed file wins
    (ties go to the earlier tool in TOOLS)."""
    base = last_shared()
    if base is None:
        base = norm_text(file_text(repo_dir() / SHARED_FILE))
    edits = []
    for order, tool in enumerate(enabled_tools(cfg)):
        p = tool.dir() / tool.instructions
        inside = split_block(file_text(p))[1] if p.is_file() else None
        if inside is not None and inside != base:
            edits.append((p.stat().st_mtime, -order, inside))
    return max(edits)[2] if edits else None


def remove_block(tool: Tool) -> bool:
    p = tool.dir() / tool.instructions
    if not p.is_file():
        return False
    return write_instructions(p, split_block(file_text(p))[0], "")


# ---------------------------------------------------------------------------
# Git


class SyncError(Exception):
    pass


# GitHub's published host keys (api.github.com/meta), so even the first
# connection to GitHub cannot be intercepted.
GITHUB_HOST_KEYS = (
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl",
    "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBEmKSENjQEezOmxkZMy7opKgwFB9"
    "nkt5YRrYMjNuG5N87uRgg6CLrbo5wAdT/y6v0mKV0U2w0WZ2YB/++Tpockg=",
    "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCj7ndNxQowgcQnjshcLrqPEiiphnt+VTTvDP6mHBL9j1aNUkY4Ue1gvwnGLVlO"
    "hGeYrnZaMgRK6+PKCUXaDbC7qtbW8gIkhL7aGCsOr/C56SJMy/BCZfxd1nWzAOxSDPgVsmerOBYfNqltV9/hWCqBywINIR+5dIg6"
    "JTJ72pcEpEjcYgXkE2YEFXV1JHnsKgbLWNlhScqb2UmyRkQyytRLtL+38TGxkxCflmO+5Z8CSSNY7GidjMIZ7Q4zMjA2n1nGrlTD"
    "kzwDCsw+wqFPGQA179cnfGWOWRVruj16z6XyvxvjJwbz0wQZ75XK5tKSb7FNyeIEs4TT4jk+S4dhPeAUC5y+bDYirYgM4GC7uEnz"
    "tnZyaVWQ7B381AK4Qdrwt51ZqExKbQpTUNn+EjqoTwvqNj4kqx5QUCI0ThS/YkOxJCXmPUWZbhjpCg56i+2aB6CmK2JGhn57K5mj"
    "0MNdBXA4/WnwH6XoPWJzK5Nyu2zB3nAZp+S5hpQs+p1vN1/wsjk=",
)


def is_github(remote: str) -> bool:
    return re.match(r"^(ssh://)?git@github\.com[:/]", remote) is not None


def hub_known_hosts(cfg: dict) -> tuple[Path, str]:
    """The companion's own known_hosts and how strictly ssh checks it: GitHub
    is pinned to its published keys, a server is trusted on first contact."""
    known = config_path().parent / "known_hosts"
    if not is_github(cfg.get("remote", "")):
        return known, "accept-new"
    have = set(known.read_text().splitlines()) if known.exists() else set()
    missing = [line for line in (f"github.com {k}" for k in GITHUB_HOST_KEYS) if line not in have]
    if missing:
        known.parent.mkdir(parents=True, exist_ok=True)
        with known.open("a") as f:
            f.write("".join(line + "\n" for line in missing))
    return known, "yes"


def git_env(cfg: dict) -> dict:
    env = dict(os.environ)
    env["GIT_TERMINAL_PROMPT"] = "0"
    key = cfg.get("key")
    if key:
        # Host keys live in the companion's own file, not ~/.ssh/known_hosts.
        known, checking = hub_known_hosts(cfg)
        env["GIT_SSH_COMMAND"] = (
            f"ssh -i {shlex.quote(key)} -o IdentitiesOnly=yes -o BatchMode=yes "
            f"-o StrictHostKeyChecking={checking} -o UserKnownHostsFile={shlex.quote(str(known))} "
            "-o ConnectTimeout=15"
        )
    return env


def git(cfg: dict, *args: str, check: bool = True, timeout: int = 60) -> subprocess.CompletedProcess:
    proc = subprocess.run(
        ["git", "-C", str(repo_dir()), *args],
        env=git_env(cfg),
        capture_output=True,
        text=True,
        errors="replace",
        timeout=timeout,
    )
    if check and proc.returncode != 0:
        raise SyncError(f"git {' '.join(args)}: {(proc.stderr or proc.stdout).strip()}")
    return proc


GITATTRIBUTES = "*.md merge=union\n*.jsonl merge=union\n"
HUB_README = (
    "# AI memory\n\nKept in step by Multiplex (multiplex-agent): each AI tool's memory in its own\n"
    "folder (claude/, codex/, ...), shared/MEMORY.md in every tool's instructions. Each machine\n"
    "pulls when a session starts and pushes when it stops. Do not put secrets here.\n"
)


def ensure_repo(cfg: dict) -> None:
    repo = repo_dir()
    if not (repo / ".git").is_dir():
        repo.mkdir(parents=True, exist_ok=True)
        git(cfg, "init", "-q", "-b", "main")
        # Commits use the machine's own git identity; a machine without one
        # gets a local name so commits still work.
        if not git(cfg, "config", "user.email", check=False).stdout.strip():
            git(cfg, "config", "user.name", f"multiplex-agent ({cfg.get('machine')})")
            git(cfg, "config", "user.email", "multiplex-agent@localhost")
    remote = cfg.get("remote")
    if remote:
        have = git(cfg, "remote", "get-url", "origin", check=False)
        if have.returncode != 0:
            git(cfg, "remote", "add", "origin", remote)
        elif have.stdout.strip() != remote:
            git(cfg, "remote", "set-url", "origin", remote)
    attrs = repo / ".gitattributes"
    if not attrs.exists():
        attrs.write_text(GITATTRIBUTES)
        (repo / "README.md").write_text(HUB_README)


def remote_has_main(cfg: dict) -> bool:
    if not cfg.get("remote"):
        return False
    proc = git(cfg, "ls-remote", "--heads", "origin", "main", timeout=45)
    return "refs/heads/main" in proc.stdout


def has_commits(cfg: dict) -> bool:
    return git(cfg, "rev-parse", "--verify", "-q", "HEAD", check=False).returncode == 0


def file_bytes(p: Path) -> bytes | None:
    try:
        return p.read_bytes()
    except OSError:
        return None


def copy_if_changed(src: Path, dst: Path) -> bool:
    return write_if_changed(file_bytes(src), dst)


def manifest_path() -> Path:
    return state_dir() / "manifest.json"


def load_manifest() -> set[str]:
    """Hub paths applied here at the last sync. Agents before 1.1 kept a
    plain list of paths inside claude/."""
    with contextlib.suppress(OSError, ValueError, KeyError, TypeError):
        data = json.loads(manifest_path().read_text())
        if isinstance(data, list):
            return {"claude/" + p for p in data}
        return set(data["paths"])
    return set()


def save_manifest(paths: set[str]) -> None:
    write_atomic(manifest_path(), json.dumps({"v": 2, "paths": sorted(paths)}))


def hub_files(cfg: dict) -> set[str]:
    """Files in the hub's working tree under the enabled tools' folders."""
    found = set()
    for tool in enabled_tools(cfg):
        root = repo_dir() / tool.id
        if root.is_dir():
            found |= {f"{tool.id}/{p.relative_to(root).as_posix()}" for p in root.rglob("*") if p.is_file()}
    return found


def enabled_prefixes(cfg: dict) -> tuple[str, ...]:
    return tuple(t.id + "/" for t in enabled_tools(cfg))


def git_remote_of(cwd: str) -> tuple[str, str]:
    def run(*a):
        try:
            p = subprocess.run(["git", "-C", cwd, *a], capture_output=True, text=True, timeout=5)
            return p.stdout.strip() if p.returncode == 0 else ""
        except (OSError, subprocess.SubprocessError):
            return ""

    return run("remote", "get-url", "origin"), run("rev-parse", "--abbrev-ref", "HEAD")


def write_session_meta(cfg: dict, path: str, src: Path) -> None:
    """Next to each synced transcript: which tool, machine, folder and
    repository it belongs to, so another machine can resume it (and clone the
    project)."""
    tool, rel = split_hub(path)
    sid = session_id_of(tool, src)
    if not sid:
        return
    info = tool.reader(src)
    cwd = info.get("cwd") or ""
    remote, branch = git_remote_of(cwd) if cwd and os.path.isdir(cwd) else ("", "")
    meta = {
        "id": sid,
        "tool": tool.id,
        "machine": cfg.get("machine"),
        "cwd": portable_path(cwd) if cwd else "",
        "remote": remote or info.get("remote", ""),
        "branch": info.get("branch") or branch,
        "title": info.get("title", ""),
        "updated": int(src.stat().st_mtime),
        "project": rel.split("/")[1] if tool.portable_projects else "",
    }
    dst = repo_dir() / "sessions" / f"{sid}.json"
    old = None
    with contextlib.suppress(OSError, ValueError):
        old = json.loads(dst.read_text())
    if old != meta:
        write_atomic(dst, json.dumps(meta, indent=1) + "\n")


def hub_bytes(path: str, src: Path) -> bytes | None:
    """What a local file puts in the hub: an instruction file without the
    shared memory block."""
    if is_instructions(path):
        return split_block(file_text(src))[0].encode()
    return file_bytes(src)


def write_if_changed(data: bytes | None, dst: Path) -> bool:
    if data is None or file_bytes(dst) == data:
        return False
    dst.parent.mkdir(parents=True, exist_ok=True)
    tmp = dst.with_name(f".{dst.name}.mx.tmp")
    tmp.write_bytes(data)
    os.replace(tmp, dst)
    return True


def sync_once(cfg: dict, push: bool = True) -> dict:
    ensure_repo(cfg)
    result = {"pulled": 0, "pushed": 0, "applied": 0, "deleted": 0, "conflict": False}
    remote = bool(cfg.get("remote"))
    if remote and remote_has_main(cfg):
        git(cfg, "fetch", "-q", "origin", "main", timeout=90)
        if not has_commits(cfg):
            git(cfg, "reset", "-q", "--hard", "origin/main")
    work = repo_dir()
    prefixes = enabled_prefixes(cfg)
    # Only the enabled tools' files: a disabled tool's files stay in the hub.
    manifest = {p for p in load_manifest() if p.startswith(prefixes)}

    # 1. What changed here goes into a commit.
    local = local_files(cfg)
    changed = 0
    for path, src in local.items():
        if write_if_changed(hub_bytes(path, src), work / path):
            changed += 1
            if is_session_file(path):
                write_session_meta(cfg, path, src)
    for path in manifest - set(local):
        target = work / path
        if target.exists() and wanted_locally(path, cfg):
            # It was here last time and is gone now: deleted on this machine.
            target.unlink()
            changed += 1
            if is_session_file(path):
                sid = session_id_of(split_hub(path)[0], Path(path))
                with contextlib.suppress(OSError):
                    (work / "sessions" / f"{sid}.json").unlink()
    shared = edited_shared(cfg)
    if shared is not None:
        target = work / SHARED_FILE
        if shared and write_if_changed(shared.encode(), target):
            changed += 1
        elif not shared and target.exists():
            target.unlink()
            changed += 1
    git(cfg, "add", "-A")
    if git(cfg, "status", "--porcelain").stdout.strip():
        git(cfg, "commit", "-q", "-m", f"Memory from {cfg.get('machine')}")
        result["pushed"] = changed

    # 2. Bring in the other machines' changes.
    if remote and git(cfg, "rev-parse", "--verify", "-q", "origin/main", check=False).returncode == 0:
        before = git(cfg, "rev-parse", "HEAD").stdout.strip()
        merge = git(cfg, "merge", "-q", "--no-edit", "-X", "theirs", "origin/main", check=False)
        if merge.returncode != 0:
            # -X theirs settles edits; what is left is changed on one side and
            # deleted on the other. Keep whichever copy still exists.
            if not git(cfg, "diff", "--name-only", "--diff-filter=U").stdout.strip():
                git(cfg, "merge", "--abort", check=False)
                raise SyncError("merge failed: " + (merge.stderr or merge.stdout).strip())
            git(cfg, "add", "-A")
            git(cfg, "commit", "-q", "--no-edit")
            result["conflict"] = True
        after = git(cfg, "rev-parse", "HEAD").stdout.strip()
        if before != after:
            diff = git(cfg, "diff", "--name-only", before, after).stdout.split()
            result["pulled"] = len([d for d in diff if d.startswith((*prefixes, "shared/"))])

    # 3. Apply the hub to this machine.
    result["applied"], result["deleted"] = apply_hub(cfg, manifest, local)

    # 4. Share.
    if push and remote and has_commits(cfg):
        ahead = git(cfg, "rev-list", "--count", "origin/main..HEAD", check=False)
        needs = ahead.returncode != 0 or ahead.stdout.strip() != "0"
        if needs:
            proc = git(cfg, "push", "-q", "origin", "HEAD:main", check=False, timeout=90)
            if proc.returncode != 0:
                raise SyncError("push rejected: " + (proc.stderr.strip() or "unknown"))
    return result


def apply_hub(cfg: dict, manifest: set[str], local: dict[str, Path]) -> tuple[int, int]:
    """Makes the enabled tools' folders match the hub's working tree: copies
    what differs, deletes what left the hub since the last sync, and writes
    the shared memory into every instruction file. Returns (applied, deleted)."""
    work = repo_dir()
    hub = hub_files(cfg)
    shared = norm_text(file_text(work / SHARED_FILE))
    applied = deleted = 0
    for path in hub:
        if not is_instructions(path) and wanted_locally(path, cfg) and copy_if_changed(work / path, hub_to_local(path)):
            applied += 1
    for path in (manifest & set(local)) - hub:
        # Was in the hub last time and is gone now: delete here too.
        if not is_instructions(path):
            with contextlib.suppress(OSError):
                hub_to_local(path).unlink()
                deleted += 1
    for tool in enabled_tools(cfg):
        path = f"{tool.id}/{tool.instructions}"
        dst = tool.dir() / tool.instructions
        if path in hub:
            outside = file_text(work / path)
        elif path in manifest and path in local:
            outside = ""  # deleted on another machine
        else:
            outside = split_block(file_text(dst))[0]
        if write_instructions(dst, outside, shared):
            applied += 1
    save_manifest({p for p in hub if wanted_locally(p, cfg)})
    write_atomic(shared_state_path(), json.dumps({"text": shared}))
    return applied, deleted


def status_path() -> Path:
    return state_dir() / "status.json"


def record_status(**fields) -> None:
    status = {}
    with contextlib.suppress(OSError, ValueError):
        status = json.loads(status_path().read_text())
    status.update(fields)
    write_atomic(status_path(), json.dumps(status))


@contextlib.contextmanager
def sync_lock(wait: bool):
    state_dir().mkdir(parents=True, exist_ok=True)
    fd = os.open(state_dir() / "sync.lock", os.O_RDWR | os.O_CREAT, 0o600)
    try:
        flags = fcntl.LOCK_EX if wait else fcntl.LOCK_EX | fcntl.LOCK_NB
        try:
            fcntl.flock(fd, flags)
        except BlockingIOError:
            yield False
            return
        yield True
    finally:
        os.close(fd)


def do_sync(cfg: dict, push: bool = True, wait: bool = True) -> dict:
    if not cfg.get("sync"):
        return {"ok": True, "skipped": "sync is off"}
    pending = state_dir() / "sync.pending"
    with sync_lock(wait) as got:
        if not got:
            # Another sync is running: ask it to go once more when done.
            pending.parent.mkdir(parents=True, exist_ok=True)
            pending.touch()
            return {"ok": True, "skipped": "busy"}
        return sync_locked(cfg, push)


def sync_locked(cfg: dict, push: bool = True) -> dict:
    """Syncs, and again if a hook asked while it ran. The caller holds the lock."""
    pending = state_dir() / "sync.pending"
    total = {"ok": True}
    for _ in range(3):
        with contextlib.suppress(FileNotFoundError):
            pending.unlink()
        try:
            result = sync_once(cfg, push=push)
        except (SyncError, subprocess.TimeoutExpired, OSError) as e:
            msg = str(e)
            record_status(last_error=msg, last_error_at=int(time.time()))
            return {"ok": False, "error": msg}
        total.update(result)
        if not pending.exists():
            break
    record_status(last_sync=int(time.time()), last_error="", last_result=total)
    return total


# ---------------------------------------------------------------------------
# Memory history: every sync is a commit, so old versions can be read back
# and restored (as a new commit; history is never rewritten).


def history_roots(cfg: dict) -> tuple[str, ...]:
    """What sync manages in the hub: the enabled tools' folders, the shared
    memory and the sessions metadata."""
    return (*(t.id for t in enabled_tools(cfg)), "shared", "sessions")


HUB_NOISE = {"README.md", ".gitattributes"}
SHOW_CAP = 200 * 1024
MACHINE_IN_MESSAGE = re.compile(r"^(?:Memory|Restored .+) from (.+)$")


def check_rev(rev: str) -> str:
    if not isinstance(rev, str) or not re.fullmatch(r"[0-9a-f]{7,40}", rev):
        raise SyncError("bad version")
    return rev


def check_path(path: str, roots: tuple[str, ...]) -> str:
    """A path inside what sync manages, relative and normalized: no "..", no
    leading "/" or "-", nothing git could read as an option."""
    if (
        not isinstance(path, str)
        or not path
        or path.startswith(("/", "-"))
        or "\\" in path
        or "\0" in path
        or posixpath.normpath(path) != path
        or ".." in path.split("/")
        or path.split("/")[0] not in roots
    ):
        raise SyncError("bad path")
    return path


def main_ref(cfg: dict) -> str:
    if git(cfg, "rev-parse", "--verify", "-q", "origin/main", check=False).returncode == 0:
        return "origin/main"
    return "HEAD"


def resolve_rev(cfg: dict, rev: str) -> str:
    """The full id of a version that is part of the hub's history."""
    check_rev(rev)
    proc = git(cfg, "rev-parse", "--verify", "-q", f"{rev}^{{commit}}", check=False)
    full = proc.stdout.strip()
    if proc.returncode != 0 or not full:
        raise SyncError("That version is not in the memory history.")
    reachable = (
        git(cfg, "merge-base", "--is-ancestor", full, ref, check=False).returncode == 0
        for ref in dict.fromkeys((main_ref(cfg), "HEAD"))
    )
    if not any(reachable):
        raise SyncError("That version is not in the memory history.")
    return full


def history_ready(cfg: dict) -> bool:
    return (repo_dir() / ".git").is_dir() and has_commits(cfg)


def fetch_quietly(cfg: dict) -> None:
    """Best effort: the local clone still has the history when offline."""
    if cfg.get("sync") and cfg.get("remote") and (repo_dir() / ".git").is_dir():
        with contextlib.suppress(SyncError, subprocess.TimeoutExpired, OSError):
            git(cfg, "fetch", "-q", "origin", "main", check=False, timeout=45)


def parse_log(raw: str) -> list[dict]:
    """Parses `git log -z --name-status` with the format below."""
    versions = []
    for record in raw.split("\x1e")[1:]:
        parts = record.split("\0")
        rev, ctime, author, subject = (parts[0].split("\x1f") + ["", "", "", ""])[:4]
        names = [p.lstrip("\n") for p in parts[1:]]
        files = []
        for i in range(0, len(names) - 1, 2):
            change, path = names[i], names[i + 1]
            if not change or path in HUB_NOISE:
                continue
            files.append({"path": path, "change": change[0] if change[0] in "AD" else "M"})
        m = MACHINE_IN_MESSAGE.match(subject)
        versions.append(
            {
                "rev": rev,
                "short": rev[:7],
                "time": int(ctime or 0),
                "machine": m.group(1) if m else author,
                "message": subject,
                "files": files,
            }
        )
    return versions


def cmd_history(cfg: dict, limit: int = 50, path: str | None = None) -> dict:
    if path is not None:
        check_path(path, history_roots(cfg))
    fetch_quietly(cfg)
    if not history_ready(cfg):
        return {"ok": True, "versions": []}
    args = [
        "--literal-pathspecs",
        "log",
        "-z",
        "--no-merges",
        "--no-renames",
        "--name-status",
        "--full-diff",
        "--format=%x1e%H%x1f%ct%x1f%an%x1f%s",
        f"--max-count={max(1, min(int(limit), 500))}",
        main_ref(cfg),
        "--",
    ]
    if path is not None:
        args.append(path)
    return {"ok": True, "versions": parse_log(git(cfg, *args).stdout)}


def capped(text: str) -> tuple[str, bool]:
    data = text.encode()
    if len(data) <= SHOW_CAP:
        return text, False
    return data[:SHOW_CAP].decode(errors="ignore"), True


def object_type(cfg: dict, rev: str, path: str) -> str:
    proc = git(cfg, "cat-file", "-t", f"{rev}:{path}", check=False)
    return proc.stdout.strip() if proc.returncode == 0 else ""


def cmd_show(cfg: dict, rev: str, path: str) -> dict:
    check_rev(rev)
    check_path(path, history_roots(cfg))
    if not history_ready(cfg):
        raise SyncError("There is no memory history on this computer yet.")
    full = resolve_rev(cfg, rev)
    kind = object_type(cfg, full, path)
    if kind and kind != "blob":
        raise SyncError("That is a folder, not a file.")
    text = git(cfg, "cat-file", "blob", f"{full}:{path}").stdout if kind else ""
    diff = git(
        cfg,
        "--literal-pathspecs",
        "show",
        "--format=",
        "-m",
        "--first-parent",
        "--no-color",
        "--no-ext-diff",
        "--no-renames",
        full,
        "--",
        path,
    ).stdout
    text, truncated = capped(text)
    diff, _ = capped(diff)
    return {
        "ok": True,
        "rev": full,
        "path": path,
        "text": text,
        "exists": bool(kind),
        "truncated": truncated,
        "diff": diff,
    }


def restore_tree(cfg: dict, rev: str, paths: tuple[str, ...]) -> int:
    """Makes `paths` in the hub's working tree and index what they were at
    `rev`. Returns how many files that changes."""
    git(cfg, "--literal-pathspecs", "rm", "-r", "-q", "--ignore-unmatch", "--", *paths)
    for path in paths:
        if object_type(cfg, rev, path):
            git(cfg, "--literal-pathspecs", "checkout", rev, "--", path)
    git(cfg, "add", "-A")
    staged = git(cfg, "diff", "--cached", "--name-only", "-z").stdout
    return len([p for p in staged.split("\0") if p])


def cmd_restore(cfg: dict, rev: str, path: str | None = None) -> dict:
    """Brings back an old version as a new commit, then shares and applies it
    the way a sync does."""
    if not cfg.get("sync"):
        return {"ok": False, "error": "Memory sync is off on this computer; turn it on to restore."}
    check_rev(rev)
    if path is not None:
        check_path(path, history_roots(cfg))
    with sync_lock(wait=True):
        first = sync_locked(cfg)
        if not first.get("ok"):
            return first
        full = resolve_rev(cfg, rev)
        paths = (path,) if path is not None else history_roots(cfg)
        try:
            changed = restore_tree(cfg, full, paths)
            if not changed:
                return {
                    "ok": True,
                    "rev": git(cfg, "rev-parse", "HEAD").stdout.strip(),
                    "restored": full[:7],
                    "files": 0,
                }
            what = path if path is not None else "memory"
            git(cfg, "commit", "-q", "-m", f"Restored {what} to {full[:7]} from {cfg.get('machine')}")
        except SyncError:
            git(cfg, "reset", "-q", "--hard", "HEAD", check=False)
            raise
        new = git(cfg, "rev-parse", "HEAD").stdout.strip()
        # Apply before syncing, or the sync would read the old files back in.
        prefixes = enabled_prefixes(cfg)
        apply_hub(cfg, {p for p in load_manifest() if p.startswith(prefixes)}, local_files(cfg))
        second = sync_locked(cfg)
        if not second.get("ok"):
            return second
    return {"ok": True, "rev": new, "restored": full[:7], "files": changed}


# ---------------------------------------------------------------------------
# Claude Code settings: hooks and environment

HOOK_TAG = "multiplex-agent hook"


def hook_command(event: str) -> str:
    return f"{shlex.quote(str(agent_path()))} hook {event}"


def our_hooks(cfg: dict) -> dict:
    hooks = {
        "SessionStart": [{"hooks": [{"type": "command", "command": hook_command("session-start"), "timeout": 45}]}],
        "Stop": [{"hooks": [{"type": "command", "command": hook_command("stop"), "async": True}]}],
        "PreToolUse": [
            {
                "matcher": "AskUserQuestion",
                "hooks": [{"type": "command", "command": hook_command("ask"), "timeout": 600}],
            }
        ],
        "PermissionRequest": [{"hooks": [{"type": "command", "command": hook_command("permission"), "timeout": 600}]}],
        "Notification": [
            {
                "matcher": "idle_prompt|agent_needs_input|elicitation_dialog",
                "hooks": [{"type": "command", "command": hook_command("notify"), "async": True}],
            }
        ],
    }
    return hooks


def is_ours(group: dict) -> bool:
    return any(HOOK_TAG in str(h.get("command", "")) for h in group.get("hooks", []))


ENV_KEYS = ("SUDO_ASKPASS", "BASH_ENV")


def settings_path() -> Path:
    return claude_dir() / "settings.json"


def install_hooks(cfg: dict) -> dict:
    """Claude Code hooks when Claude is enabled, Codex's notify when Codex is."""
    ids = {t.id for t in enabled_tools(cfg)}
    res = {"codex_notify": set_codex_notify("codex" in ids)}
    if "claude" not in ids:
        with contextlib.suppress(ValueError):
            res.update(uninstall_claude_hooks())
        return res
    res.update(install_claude_hooks(cfg))
    return res


def uninstall_hooks() -> dict:
    set_codex_notify(False)
    return uninstall_claude_hooks()


def install_claude_hooks(cfg: dict) -> dict:
    path = settings_path()
    settings = {}
    if path.exists():
        try:
            settings = json.loads(path.read_text() or "{}")
        except ValueError as e:
            raise SyncError(f"{path} is not valid JSON, so the hooks were not added: {e}") from e
    hooks = settings.setdefault("hooks", {})
    for event, groups in hooks.items():
        hooks[event] = [g for g in groups if not is_ours(g)]
    for event, groups in our_hooks(cfg).items():
        hooks.setdefault(event, []).extend(groups)
    for event in [e for e, g in hooks.items() if not g]:
        del hooks[event]
    env = settings.setdefault("env", {})
    if cfg.get("root"):
        env["SUDO_ASKPASS"] = str(base_dir() / "askpass")
        env["BASH_ENV"] = str(base_dir() / "bash_env")
    else:
        for k in ENV_KEYS:
            if str(env.get(k, "")).startswith(str(base_dir())):
                del env[k]
    if not env:
        del settings["env"]
    write_atomic(path, json.dumps(settings, indent=2) + "\n")
    write_root_helpers()
    return {"settings": str(path)}


def uninstall_claude_hooks() -> dict:
    path = settings_path()
    if not path.exists():
        return {"removed": 0}
    settings = json.loads(path.read_text() or "{}")
    removed = 0
    hooks = settings.get("hooks", {})
    for event in list(hooks):
        keep = [g for g in hooks[event] if not is_ours(g)]
        removed += len(hooks[event]) - len(keep)
        if keep:
            hooks[event] = keep
        else:
            del hooks[event]
    if "hooks" in settings and not settings["hooks"]:
        del settings["hooks"]
    env = settings.get("env", {})
    for k in ENV_KEYS:
        if str(env.get(k, "")).startswith(str(base_dir())):
            del env[k]
    if "env" in settings and not env:
        del settings["env"]
    write_atomic(path, json.dumps(settings, indent=2) + "\n")
    return {"removed": removed}


# Codex runs the `notify` program of its config.toml after every turn, with
# a JSON argument: {"type": "agent-turn-complete", "thread-id", "turn-id",
# "cwd", "input-messages", "last-assistant-message"}. The line is ours when
# it carries NOTIFY_TAG; a notify the user set up is never replaced.
NOTIFY_TAG = "# multiplex-agent hook"


def codex_config() -> Path:
    return TOOLS["codex"].dir() / "config.toml"


def set_codex_notify(on: bool) -> bool:
    """Adds (or removes) our notify line. Returns whether it is in place."""
    path = codex_config()
    if not path.parent.is_dir():
        return False
    text = file_text(path) if path.exists() else ""
    kept = "".join(line for line in text.splitlines(keepends=True) if NOTIFY_TAG not in line)
    top = re.split(r"(?m)^\s*\[", kept, maxsplit=1)[0]
    theirs = re.search(r"(?m)^\s*notify\s*=", top) is not None
    new = kept
    if on and not theirs:
        new = f"notify = {json.dumps([str(agent_path()), 'codex-notify'])}  {NOTIFY_TAG}\n" + kept
    if new != text:
        try:
            import tomllib  # Python 3.11+

            tomllib.loads(new)  # never leave Codex a config it cannot read
        except ImportError:
            pass
        except ValueError:
            return False
        write_atomic(path, new, mode=path.stat().st_mode & 0o777 if path.exists() else 0o600)
    return on and not theirs


def codex_notify(cfg: dict, payload: str) -> None:
    """Codex finished a turn: push the memory and tell the phone."""
    try:
        event = json.loads(payload)
    except ValueError:
        return
    if not isinstance(event, dict) or event.get("type") != "agent-turn-complete":
        return
    if cfg.get("sync"):
        do_sync(cfg, push=True, wait=False)
    last = event.get("last-assistant-message")
    if last:
        notice(
            cfg,
            f"Codex finished on {cfg.get('machine')}",
            short(last, 240),
            agent="codex",
            session_id=str(event.get("thread-id", "")),
            cwd=portable_path(str(event.get("cwd", ""))),
        )


def codex_notify_installed() -> bool:
    return NOTIFY_TAG in file_text(codex_config())


def write_root_helpers() -> None:
    """sudo asks the phone for the password when Claude runs it without a
    terminal: BASH_ENV makes `sudo` mean `sudo -A` in Claude's shell, and the
    askpass helper asks the phone."""
    agent = shlex.quote(str(agent_path()))
    askpass = base_dir() / "askpass"
    write_atomic(askpass, f'#!/bin/sh\nexec {agent} askpass "$@"\n', mode=0o755)
    bash_env = base_dir() / "bash_env"
    write_atomic(
        bash_env,
        "# Added by Multiplex: sudo asks the phone when there is no terminal.\n"
        'sudo() { if [ -t 0 ]; then command sudo "$@"; else command sudo -A "$@"; fi; }\n',
    )


# ---------------------------------------------------------------------------
# Relay: questions, permissions and root passwords for the phone

PHONE_FRESH = 45  # seconds a phone poll counts as "watching"


def heartbeat_path() -> Path:
    return state_dir() / "phone.seen"


def phone_watching() -> bool:
    try:
        return time.time() - heartbeat_path().stat().st_mtime < PHONE_FRESH
    except OSError:
        return False


def screen_locked() -> bool:
    for cmd in (["omarchy-hyprland-session-locked"], ["pgrep", "-x", "hyprlock"]):
        if shutil.which(cmd[0]):
            with contextlib.suppress(OSError, subprocess.SubprocessError):
                if subprocess.run(cmd, capture_output=True, timeout=3, env=desktop_env()).returncode == 0:
                    return True
    return False


def relay_active(cfg: dict) -> bool:
    mode = cfg.get("relay", "always")
    if mode == "off" or not phone_watching():
        return False
    if mode == "locked":
        return screen_locked()
    return True


def new_request(cfg: dict, kind: str, **fields) -> dict:
    req = {
        "id": uuid.uuid4().hex[:12],
        "kind": kind,
        "machine": cfg.get("machine"),
        "created": int(time.time()),
        **fields,
    }
    inbox_dir().mkdir(parents=True, exist_ok=True)
    os.chmod(inbox_dir(), 0o700)
    write_atomic(inbox_dir() / f"{req['id']}.json", json.dumps(req), mode=0o600)
    return req


def wait_answer(cfg: dict, req_id: str, poll: float = 0.25) -> dict | None:
    """Waits for the phone's answer. Gives up (None) when the phone stops
    watching or the time is up, so the question falls back to the terminal."""
    ans = inbox_dir() / f"{req_id}.answer"
    deadline = time.time() + int(cfg.get("wait", 540))
    try:
        while time.time() < deadline:
            if ans.exists():
                try:
                    return json.loads(ans.read_text())
                except ValueError:
                    return None
            if not phone_watching():
                return None
            time.sleep(poll)
        return None
    finally:
        for p in (ans, inbox_dir() / f"{req_id}.json"):
            with contextlib.suppress(OSError):
                p.unlink()


def notice(cfg: dict, title: str, body: str, **extra) -> None:
    if cfg.get("relay", "always") == "off":
        return
    new_request(cfg, "notice", title=title, body=body, **extra)


def read_stdin_json() -> dict:
    try:
        data = sys.stdin.read()
        return json.loads(data) if data.strip() else {}
    except ValueError:
        return {}


def short(text: str, n: int = 300) -> str:
    text = " ".join(str(text).split())
    return text if len(text) <= n else text[: n - 1] + "…"


def describe_tool(tool: str, data: dict) -> str:
    if tool == "Bash":
        return str(data.get("command", ""))
    for key in ("file_path", "path", "url", "pattern", "prompt"):
        if key in data:
            return f"{key}: {data[key]}"
    return short(json.dumps(data), 400)


def hook_ask(cfg: dict, event: dict) -> dict | None:
    data = event.get("tool_input") or {}
    questions = data.get("questions") or []
    if not questions or not relay_active(cfg):
        return None
    req = new_request(
        cfg,
        "question",
        session_id=event.get("session_id", ""),
        cwd=portable_path(event.get("cwd", "")),
        questions=questions,
    )
    answer = wait_answer(cfg, req["id"])
    if not answer or answer.get("skip"):
        return None
    given = answer.get("answers") or {}
    answers = {}
    for q in questions:
        text = q.get("question", "")
        value = given.get(text)
        if isinstance(value, list):
            value = ", ".join(str(v) for v in value)
        if value:
            answers[text] = str(value)
    if not answers:
        return None
    return {
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "allow",
            "updatedInput": {**data, "answers": answers},
        }
    }


def hook_permission(cfg: dict, event: dict) -> dict | None:
    if not relay_active(cfg):
        return None
    tool = event.get("tool_name", "")
    data = event.get("tool_input") or {}
    req = new_request(
        cfg,
        "permission",
        session_id=event.get("session_id", ""),
        cwd=portable_path(event.get("cwd", "")),
        tool=tool,
        detail=describe_tool(tool, data),
        description=str(data.get("description", "")),
    )
    answer = wait_answer(cfg, req["id"])
    if not answer or answer.get("skip"):
        return None
    if answer.get("behavior") == "allow":
        decision = {"behavior": "allow"}
    else:
        decision = {
            "behavior": "deny",
            "message": answer.get("message") or "Not allowed from the phone.",
            "interrupt": bool(answer.get("interrupt")),
        }
    return {"hookSpecificOutput": {"hookEventName": "PermissionRequest", "decision": decision}}


def sudo_command() -> str:
    """The command sudo is about to run, read from sudo's own arguments."""
    try:
        raw = Path(f"/proc/{os.getppid()}/cmdline").read_bytes()
    except OSError:
        return ""
    args = [a.decode(errors="replace") for a in raw.split(b"\0") if a]
    while args and (args[0].endswith("sudo") or args[0].startswith("-")):
        args.pop(0)
    return " ".join(args)


PHONE_GRACE = 20  # seconds sudo waits for the phone to check in


def phone_checks_in(cfg: dict, grace: float = PHONE_GRACE) -> bool:
    """Whether the relay is on and a phone is watching, giving one that is
    between polls (just reconnected, or the app was briefly paused) a moment."""
    deadline = time.time() + grace
    while not relay_active(cfg):
        if cfg.get("relay") == "off" or time.time() >= deadline:
            return False
        time.sleep(0.5)
    return True


def cmd_askpass(cfg: dict, prompt: str) -> int:
    if not cfg.get("root") or not phone_checks_in(cfg):
        sys.stderr.write("multiplex: no phone is watching to approve root\n")
        return 1
    req = new_request(cfg, "sudo", prompt=prompt, command=sudo_command(), user=os.environ.get("USER", ""))
    answer = wait_answer(cfg, req["id"])
    if not answer or not answer.get("password"):
        return 1
    sys.stdout.write(answer["password"] + "\n")
    return 0


def hook_event(cfg: dict, name: str) -> int:
    event = read_stdin_json()
    result = None
    if name == "session-start":
        if cfg.get("sync") and cfg.get("remote"):
            do_sync(cfg, push=False, wait=False)
    elif name == "stop":
        if cfg.get("sync"):
            do_sync(cfg, push=True, wait=False)
        last = event.get("last_assistant_message")
        if last and not event.get("stop_hook_active"):
            notice(
                cfg,
                f"Claude finished on {cfg.get('machine')}",
                short(last, 240),
                session_id=event.get("session_id", ""),
                cwd=portable_path(event.get("cwd", "")),
            )
    elif name == "ask":
        result = hook_ask(cfg, event)
    elif name == "permission":
        result = hook_permission(cfg, event)
    elif name == "notify":
        notice(
            cfg,
            event.get("title") or f"Claude on {cfg.get('machine')}",
            short(event.get("message", ""), 240),
            type=event.get("notification_type", ""),
            session_id=event.get("session_id", ""),
        )
    if result:
        out(result)
    return 0


def inbox_items() -> list[dict]:
    items = []
    for p in sorted(inbox_dir().glob("*.json")):
        with contextlib.suppress(OSError, ValueError):
            items.append(json.loads(p.read_text()))
    return items


def cmd_inbox_wait(timeout: float, known: frozenset[str] = frozenset()) -> dict:
    """Long poll for the phone. Marks the phone as watching, and returns as
    soon as there is a notice or the open requests differ from `known` (the
    ids the phone already shows), or after `timeout` seconds."""
    deadline = time.time() + timeout
    heartbeat_path().parent.mkdir(parents=True, exist_ok=True)
    drop_orphan_answers()
    while True:
        heartbeat_path().touch()
        items = inbox_items()
        notices = [i for i in items if i.get("kind") == "notice"]
        requests = [i for i in items if i.get("kind") != "notice"]
        if notices or {r["id"] for r in requests} != known or time.time() >= deadline:
            for n in notices:
                with contextlib.suppress(OSError):
                    (inbox_dir() / f"{n['id']}.json").unlink()
            return {"requests": requests, "notices": notices, "now": int(time.time())}
        time.sleep(0.25)


def drop_orphan_answers(older_than: float = 60) -> None:
    """Answers whose question is gone (Claude stopped waiting) hold nothing
    anyone will read, and may hold a password: delete them."""
    if not inbox_dir().is_dir():
        return
    cutoff = time.time() - older_than
    for p in inbox_dir().glob("*.answer*"):
        req = inbox_dir() / (p.name.split(".", 1)[0] + ".json")
        with contextlib.suppress(OSError):
            if not req.exists() and p.stat().st_mtime < cutoff:
                p.unlink()


def cmd_inbox_answer(req_id: str, answer: dict) -> dict:
    if not re.fullmatch(r"[0-9a-f]{6,32}", req_id):
        return {"ok": False, "error": "bad id"}
    if not (inbox_dir() / f"{req_id}.json").exists():
        return {"ok": False, "error": "This question was already answered or has expired."}
    write_atomic(inbox_dir() / f"{req_id}.answer", json.dumps(answer), mode=0o600)
    return {"ok": True}


# ---------------------------------------------------------------------------
# Sessions: continue work from another machine


def session_tools() -> list[Tool]:
    return [t for t in TOOLS.values() if t.transcripts and t.resume]


def cmd_sessions_list(cfg: dict, limit: int) -> dict:
    found: dict[str, dict] = {}
    meta_dir = repo_dir() / "sessions"
    for p in meta_dir.glob("*.json") if meta_dir.is_dir() else []:
        with contextlib.suppress(OSError, ValueError, KeyError, TypeError):
            m = json.loads(p.read_text())
            m.setdefault("tool", "claude")  # written by an agent before 1.1
            found[m["id"]] = m
    for tool in enabled_tools(cfg):
        root = tool.dir()
        if not tool.transcripts or not tool.resume or not root.is_dir():
            continue
        for t in root.glob(tool.transcripts):
            sid = session_id_of(tool, t)
            if not sid:
                continue
            mtime = int(t.stat().st_mtime)
            path = to_hub(tool, str(t.relative_to(root)).replace(os.sep, "/"))
            # The hub's record stands unless work went on here since: a copy
            # pulled from the hub is newer on disk but the same session.
            if sid in found and (
                found[sid].get("updated", 0) >= mtime or file_bytes(repo_dir() / path) == file_bytes(t)
            ):
                continue
            info = tool.reader(t)
            found[sid] = {
                "id": sid,
                "tool": tool.id,
                "machine": cfg.get("machine"),
                "cwd": portable_path(info["cwd"]) if info["cwd"] else "",
                "branch": info["branch"],
                "title": info["title"],
                "updated": mtime,
                "project": path.split("/")[2] if tool.portable_projects else "",
                "remote": found.get(sid, {}).get("remote", "") or info.get("remote", ""),
            }
    items = sorted(found.values(), key=lambda m: m.get("updated", 0), reverse=True)[:limit]
    return {"machine": cfg.get("machine"), "sessions": items}


def find_transcript(tool: Tool, sid: str) -> Path | None:
    """The session's file here, or else its copy from the hub put in place."""
    root = tool.dir()
    for t in root.glob(tool.transcripts) if root.is_dir() else []:
        if session_id_of(tool, t) == sid:
            return t
    hub = repo_dir() / tool.id
    for t in hub.glob(tool.transcripts) if hub.is_dir() else []:
        if session_id_of(tool, t) == sid:
            dst = hub_to_local(tool.id + "/" + str(t.relative_to(hub)).replace(os.sep, "/"))
            copy_if_changed(t, dst)
            return dst
    return None


def cmd_sessions_prepare(cfg: dict, sid: str) -> dict:
    if not re.fullmatch(r"[A-Za-z0-9-]{8,64}", sid):
        return {"ok": False, "error": "bad session id"}
    if cfg.get("sync") and cfg.get("remote"):
        result = do_sync(cfg, push=False)
        if not result.get("ok"):
            return {"ok": False, "error": result.get("error", "sync failed")}
    meta = {}
    with contextlib.suppress(OSError, ValueError):
        meta = json.loads((repo_dir() / "sessions" / f"{sid}.json").read_text())
    named = TOOLS.get(meta.get("tool") or "claude") if meta else None
    candidates = [named] if named in session_tools() else session_tools()
    tool = transcript = None
    for tool in candidates:
        transcript = find_transcript(tool, sid)
        if transcript is not None:
            break
    if transcript is None:
        return {"ok": False, "error": "That session is not in the hub yet. Sync on the machine it ran on first."}
    info = tool.reader(transcript)
    cwd_portable = meta.get("cwd") or portable_path(info["cwd"])
    cwd = local_path(cwd_portable) if cwd_portable else str(home())
    exists = os.path.isdir(cwd)
    remote = meta.get("remote") or info.get("remote", "")
    branch = meta.get("branch") or info["branch"]
    q = shlex.quote
    resume = tool.resume.format(id=q(sid))
    if exists:
        command = f"cd {q(cwd)} && {resume}"
    elif remote:
        checkout = f" && git checkout {q(branch)}" if branch and branch != "HEAD" else ""
        command = f"git clone {q(remote)} {q(cwd)} && cd {q(cwd)}{checkout} && {resume}"
    else:
        command = f"mkdir -p {q(cwd)} && cd {q(cwd)} && {resume}"
    return {
        "ok": True,
        "id": sid,
        "tool": tool.id,
        "cwd": cwd,
        "exists": exists,
        "remote": remote,
        "branch": branch,
        "title": meta.get("title") or info["title"],
        "machine": meta.get("machine", ""),
        "command": command,
    }


# ---------------------------------------------------------------------------
# Omarchy desktop


def desktop_env() -> dict:
    """The environment of the user's graphical session, found from its runtime
    folder, so commands run over SSH reach the desktop."""
    env = dict(os.environ)
    runtime = env.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"
    env["XDG_RUNTIME_DIR"] = runtime
    if not env.get("WAYLAND_DISPLAY"):
        sockets = sorted(glob.glob(os.path.join(runtime, "wayland-[0-9]")))
        if sockets:
            env["WAYLAND_DISPLAY"] = os.path.basename(sockets[0])
    if not env.get("HYPRLAND_INSTANCE_SIGNATURE"):
        sigs = sorted(glob.glob(os.path.join(runtime, "hypr", "*")), key=lambda p: os.path.getmtime(p), reverse=True)
        if sigs:
            env["HYPRLAND_INSTANCE_SIGNATURE"] = os.path.basename(sigs[0])
    env.setdefault("DBUS_SESSION_BUS_ADDRESS", f"unix:path={runtime}/bus")
    omarchy_bin = "/usr/share/omarchy/bin"
    local_bin = str(home() / ".local" / "share" / "omarchy" / "bin")
    env["PATH"] = ":".join(p for p in (local_bin, omarchy_bin, env.get("PATH", "")) if p)
    return env


def is_omarchy() -> bool:
    return (home() / ".local" / "share" / "omarchy").is_dir() or Path("/usr/share/omarchy").is_dir()


def run_desktop(args: list[str], stdin: str | None = None, timeout: int = 15) -> subprocess.CompletedProcess:
    return subprocess.run(args, input=stdin, capture_output=True, text=True, timeout=timeout, env=desktop_env())


def first_present(*names: str) -> str | None:
    env = desktop_env()
    for n in names:
        if shutil.which(n, path=env["PATH"]):
            return n
    return None


def theme_name() -> str:
    for p in (
        home() / ".local" / "state" / "omarchy" / "current" / "theme.name",
        home() / ".config" / "omarchy" / "current" / "theme.name",
    ):
        with contextlib.suppress(OSError):
            name = p.read_text().strip()
            if name:
                return name
    link = home() / ".config" / "omarchy" / "current" / "theme"
    with contextlib.suppress(OSError):
        return Path(os.readlink(link)).name
    return ""


def theme_names() -> list[str]:
    names = set()
    for base in (
        Path("/usr/share/omarchy/themes"),
        home() / ".local" / "share" / "omarchy" / "themes",
        home() / ".config" / "omarchy" / "themes",
    ):
        if base.is_dir():
            names.update(p.name for p in base.iterdir() if p.is_dir())
    return sorted(names)


def cmd_desktop(action: str, value: str | None) -> dict:
    def done(proc: subprocess.CompletedProcess, **extra) -> dict:
        ok = proc.returncode == 0
        res = {"ok": ok, **extra}
        if not ok:
            res["error"] = (proc.stderr or proc.stdout).strip()[:300] or f"exit {proc.returncode}"
        return res

    if action == "info":
        return {
            "ok": True,
            "omarchy": is_omarchy(),
            "theme": theme_name(),
            "locked": screen_locked(),
            "wayland": bool(desktop_env().get("WAYLAND_DISPLAY")),
        }
    if action == "themes":
        return {"ok": True, "current": theme_name(), "themes": theme_names()}
    if action == "theme-set":
        cmd = first_present("omarchy-theme-set")
        if not cmd or not value:
            return {"ok": False, "error": "omarchy-theme-set is not available"}
        return done(run_desktop([cmd, value], timeout=60), theme=value)
    if action == "lock":
        cmd = first_present("omarchy-system-lock", "omarchy-lock-screen", "hyprlock", "loginctl")
        if cmd == "loginctl":
            return done(run_desktop(["loginctl", "lock-session"]))
        if cmd == "hyprlock":
            subprocess.Popen(
                ["hyprlock"],
                env=desktop_env(),
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
            return {"ok": True}
        return done(run_desktop([cmd])) if cmd else {"ok": False, "error": "no screen locker found"}
    if action == "clipboard-get":
        proc = run_desktop(["wl-paste", "--no-newline"])
        return {"ok": proc.returncode == 0, "text": proc.stdout[:200000]}
    if action == "clipboard-set":
        if value == "@file":
            src = inbox_dir() / "clipboard.in"
            try:
                text = src.read_text()
            finally:
                with contextlib.suppress(OSError):
                    src.unlink()
        else:
            text = sys.stdin.read()
        return done(run_desktop(["wl-copy"], stdin=text))
    if action == "screenshot":
        path = state_dir() / "screenshot.png"
        path.parent.mkdir(parents=True, exist_ok=True)
        return done(run_desktop(["grim", str(path)], timeout=20), path=str(path))
    if action == "volume":
        if value is not None:
            pct = max(0, min(150, int(value)))
            proc = run_desktop(["wpctl", "set-volume", "@DEFAULT_AUDIO_SINK@", f"{pct}%"])
            if proc.returncode != 0:
                return done(proc)
        proc = run_desktop(["wpctl", "get-volume", "@DEFAULT_AUDIO_SINK@"])
        m = re.search(r"([0-9.]+)", proc.stdout)
        return {
            "ok": proc.returncode == 0,
            "volume": round(float(m.group(1)) * 100) if m else None,
            "muted": "MUTED" in proc.stdout,
        }
    if action == "mute":
        return done(run_desktop(["wpctl", "set-mute", "@DEFAULT_AUDIO_SINK@", "toggle"]))
    if action in ("play-pause", "next", "previous"):
        return done(run_desktop(["playerctl", action]))
    if action == "notify":
        title, _, body = (value or "").partition("\n")
        cmd = first_present("notify-send")
        return (
            done(run_desktop([cmd, title or "Multiplex", body]))
            if cmd
            else {"ok": False, "error": "notify-send not found"}
        )
    if action == "open":
        if not value or not re.match(r"^(https?://|file://|/)", value):
            return {"ok": False, "error": "only links and paths can be opened"}
        subprocess.Popen(
            ["xdg-open", value],
            env=desktop_env(),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        return {"ok": True}
    if action == "agent":
        if not value:
            return {"ok": False, "error": "no prompt"}
        cmd = first_present("omarchy-agent-prompt")
        if not cmd:
            return {"ok": False, "error": "omarchy-agent-prompt is not available"}
        launch = (
            ["hyprctl", "dispatch", "exec", f"{cmd} {shlex.quote(value)}"] if first_present("hyprctl") else [cmd, value]
        )
        return done(run_desktop(launch))
    return {"ok": False, "error": f"unknown action {action}"}


# ---------------------------------------------------------------------------
# Setup and status


def cmd_setup(args) -> dict:
    cfg = load_config()
    for key in ("machine", "remote", "key"):
        v = getattr(args, key, None)
        if v is not None:
            cfg[key] = v
    if args.sessions is not None:
        cfg["sessions"] = args.sessions == "on"
    if args.sync is not None:
        cfg["sync"] = args.sync == "on"
    if args.relay is not None:
        cfg["relay"] = args.relay
    if args.root is not None:
        cfg["root"] = args.root == "on"
    if cfg.get("key"):
        with contextlib.suppress(OSError):
            os.chmod(cfg["key"], 0o600)
    save_config(cfg)
    res = {"ok": True, "config": public_config(cfg)}
    if not args.no_hooks:
        try:
            res.update(install_hooks(cfg))
        except SyncError as e:
            return {"ok": False, "error": str(e)}
    link = home() / ".local" / "bin" / "multiplex-agent"
    with contextlib.suppress(OSError):
        link.parent.mkdir(parents=True, exist_ok=True)
        if link.is_symlink() or not link.exists():
            if link.is_symlink():
                link.unlink()
            link.symlink_to(agent_path())
    if cfg.get("sync") and cfg.get("remote") and not args.no_sync:
        res["sync"] = do_sync(cfg)
        res["ok"] = res["sync"].get("ok", False)
        if not res["ok"]:
            res["error"] = res["sync"].get("error")
    return res


def public_config(cfg: dict) -> dict:
    return {k: cfg.get(k) for k in ("machine", "remote", "sync", "sessions", "days", "relay", "root")} | {
        "key": bool(cfg.get("key")),
        "tools": [t.id for t in enabled_tools(cfg)],
    }


def tools_list(cfg: dict) -> list[dict]:
    enabled = {t.id for t in enabled_tools(cfg)}
    return [
        {
            "id": t.id,
            "label": t.label,
            "installed": t.installed(),
            "enabled": t.id in enabled,
            "memory": bool(t.memory),
            "sessions": bool(t.transcripts and t.resume),
            "relay": bool(t.relay),
        }
        for t in TOOLS.values()
    ]


def cmd_tools(cfg: dict, enable: list[str], disable: list[str]) -> dict:
    """Lists the tools, or turns some on or off. Turning one off takes the
    shared memory block out of its instruction file; its files stay in the
    hub for the machines that still use it."""
    unknown = [i for i in (*enable, *disable) if i not in TOOLS]
    if unknown:
        return {"ok": False, "error": f"unknown tool {unknown[0]}"}
    if enable or disable:
        ids = [t.id for t in enabled_tools(cfg)]
        ids = [i for i in TOOLS if (i in ids or i in enable) and i not in disable]
        cfg["tools"] = ids
        save_config(cfg)
        for tool_id in disable:
            remove_block(TOOLS[tool_id])
        if hooks_installed() or codex_notify_installed():
            with contextlib.suppress(SyncError, OSError):
                install_hooks(cfg)
    return {"ok": True, "tools": tools_list(cfg)}


def hooks_installed() -> bool:
    with contextlib.suppress(OSError, ValueError):
        settings = json.loads(settings_path().read_text())
        return any(is_ours(g) for groups in settings.get("hooks", {}).values() for g in groups)
    return False


def cmd_status(cfg: dict) -> dict:
    status = {}
    with contextlib.suppress(OSError, ValueError):
        status = json.loads(status_path().read_text())
    return {
        "ok": True,
        "version": VERSION,
        "machine": cfg.get("machine"),
        "home": str(home()),
        "config": public_config(cfg),
        "hooks": hooks_installed(),
        "claude": TOOLS["claude"].installed(),
        "tools": [t.id for t in enabled_tools(cfg)],
        "omarchy": is_omarchy(),
        "last_sync": status.get("last_sync", 0),
        "last_error": status.get("last_error", ""),
        "pending": len([i for i in inbox_items() if i.get("kind") != "notice"]) if inbox_dir().is_dir() else 0,
    }


def cmd_hub_init(path: str, pubkey: str) -> dict:
    """Run on the VPS that hosts the hub: a bare repository, and the sync key
    allowed in with git-shell only (no terminal, no forwarding)."""
    repo = Path(local_path(path))
    if not (repo / "HEAD").exists():
        repo.mkdir(parents=True, exist_ok=True)
        proc = subprocess.run(["git", "init", "-q", "--bare", "-b", "main", str(repo)], capture_output=True, text=True)
        if proc.returncode != 0:
            return {"ok": False, "error": proc.stderr.strip()}
    if pubkey:
        if not re.fullmatch(r"(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256) [A-Za-z0-9+/=]+( [^\n]*)?", pubkey.strip()):
            return {"ok": False, "error": "that is not a public key"}
        shell = shutil.which("git-shell") or "git-shell"
        line = f'command="{shell} -c \\"$SSH_ORIGINAL_COMMAND\\"",restrict {pubkey.strip()}'
        auth = home() / ".ssh" / "authorized_keys"
        auth.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        existing = auth.read_text() if auth.exists() else ""
        key_body = pubkey.strip().split()[1]
        if key_body not in existing:
            with auth.open("a") as f:
                if existing and not existing.endswith("\n"):
                    f.write("\n")
                f.write(line + "\n")
            os.chmod(auth, 0o600)
    return {"ok": True, "path": str(repo)}


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(prog="multiplex-agent")
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("version")
    sub.add_parser("status")
    s = sub.add_parser("setup")
    s.add_argument("--machine")
    s.add_argument("--remote")
    s.add_argument("--key")
    s.add_argument("--sync", choices=("on", "off"))
    s.add_argument("--sessions", choices=("on", "off"))
    s.add_argument("--relay", choices=RELAY_MODES)
    s.add_argument("--root", choices=("on", "off"))
    s.add_argument("--no-hooks", action="store_true")
    s.add_argument("--no-sync", action="store_true")
    sub.add_parser("uninstall")
    tl = sub.add_parser("tools")
    tl.add_argument("--enable", action="append", default=[], metavar="ID")
    tl.add_argument("--disable", action="append", default=[], metavar="ID")
    cn = sub.add_parser("codex-notify")
    cn.add_argument("payload", nargs="?", default="")
    sy = sub.add_parser("sync")
    sy.add_argument("--no-push", action="store_true")
    h = sub.add_parser("hook")
    h.add_argument("event", choices=("session-start", "stop", "ask", "permission", "notify"))
    a = sub.add_parser("askpass")
    a.add_argument("prompt", nargs="?", default="Password:")
    i = sub.add_parser("inbox")
    isub = i.add_subparsers(dest="inbox_cmd", required=True)
    iw = isub.add_parser("wait")
    iw.add_argument("--timeout", type=float, default=25)
    iw.add_argument("--known", default="", help="comma-separated ids the phone already has")
    ia = isub.add_parser("answer")
    ia.add_argument("id")
    isub.add_parser("list")
    se = sub.add_parser("sessions")
    ssub = se.add_subparsers(dest="sessions_cmd", required=True)
    sl = ssub.add_parser("list")
    sl.add_argument("--limit", type=int, default=40)
    sp = ssub.add_parser("prepare")
    sp.add_argument("id")
    d = sub.add_parser("desktop")
    d.add_argument("action")
    d.add_argument("value", nargs="?")
    hs = sub.add_parser("history")
    hs.add_argument("--limit", type=int, default=50)
    hs.add_argument("--path")
    sh = sub.add_parser("show")
    sh.add_argument("rev")
    sh.add_argument("path")
    rs = sub.add_parser("restore")
    rs.add_argument("rev")
    rs.add_argument("--path")
    hi = sub.add_parser("hub-init")
    hi.add_argument("--path", default="~/multiplex-memory.git")
    hi.add_argument("--pubkey", default="")

    args = p.parse_args(argv)
    cfg = load_config()
    if args.cmd == "version":
        out({"version": VERSION})
    elif args.cmd == "status":
        out(cmd_status(cfg))
    elif args.cmd == "setup":
        res = cmd_setup(args)
        out(res)
        return 0 if res.get("ok") else 1
    elif args.cmd == "uninstall":
        out({"ok": True, **uninstall_hooks()})
    elif args.cmd == "tools":
        res = cmd_tools(cfg, args.enable, args.disable)
        out(res)
        return 0 if res.get("ok") else 1
    elif args.cmd == "codex-notify":
        try:
            codex_notify(cfg, args.payload)
        except Exception as e:  # never break Codex
            sys.stderr.write(f"multiplex-agent: {e}\n")
        return 0
    elif args.cmd == "sync":
        res = do_sync(cfg, push=not args.no_push)
        out(res)
        return 0 if res.get("ok") else 1
    elif args.cmd == "hook":
        try:
            return hook_event(cfg, args.event)
        except Exception as e:  # a hook must never break Claude
            sys.stderr.write(f"multiplex-agent: {e}\n")
            return 0
    elif args.cmd == "askpass":
        return cmd_askpass(cfg, args.prompt)
    elif args.cmd == "inbox":
        if args.inbox_cmd == "wait":
            known = frozenset(filter(None, args.known.split(",")))
            out(cmd_inbox_wait(max(0.0, min(args.timeout, 55)), known))
        elif args.inbox_cmd == "answer":
            try:
                answer = json.loads(sys.stdin.read() or "{}")
            except ValueError:
                out({"ok": False, "error": "answer is not JSON"})
                return 1
            res = cmd_inbox_answer(args.id, answer)
            out(res)
            return 0 if res["ok"] else 1
        else:
            out({"requests": inbox_items() if inbox_dir().is_dir() else []})
    elif args.cmd == "sessions":
        if args.sessions_cmd == "list":
            out(cmd_sessions_list(cfg, args.limit))
        else:
            res = cmd_sessions_prepare(cfg, args.id)
            out(res)
            return 0 if res.get("ok") else 1
    elif args.cmd == "desktop":
        try:
            res = cmd_desktop(args.action, args.value)
        except (OSError, subprocess.SubprocessError, ValueError) as e:
            res = {"ok": False, "error": str(e)}
        out(res)
        return 0 if res.get("ok") else 1
    elif args.cmd in ("history", "show", "restore"):
        try:
            if args.cmd == "history":
                res = cmd_history(cfg, args.limit, args.path)
            elif args.cmd == "show":
                res = cmd_show(cfg, args.rev, args.path)
            else:
                res = cmd_restore(cfg, args.rev, args.path)
        except (SyncError, subprocess.TimeoutExpired, OSError) as e:
            res = {"ok": False, "error": str(e)}
        out(res)
        return 0 if res.get("ok") else 1
    elif args.cmd == "hub-init":
        res = cmd_hub_init(args.path, args.pubkey)
        out(res)
        return 0 if res.get("ok") else 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
