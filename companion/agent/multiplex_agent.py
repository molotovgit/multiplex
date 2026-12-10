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
import gzip
import hashlib
import json
import os
import posixpath
import re
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import time
import uuid
import zlib
from collections.abc import Callable
from dataclasses import dataclass
from fnmatch import fnmatchcase
from pathlib import Path

VERSION = "1.7.0"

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
    "tmux": False,  # start the AI tools in tmux so the phone can message them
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


# A transcript can be 100 MB; its folder and first words are at the start,
# its latest branch and summary at the end.
TRANSCRIPT_EDGE = 256 * 1024


def transcript_lines(path: Path) -> list[str]:
    """The whole lines in the first and last TRANSCRIPT_EDGE bytes."""
    with path.open("rb") as f:
        size = f.seek(0, os.SEEK_END)
        f.seek(0)
        if size <= 2 * TRANSCRIPT_EDGE:
            return f.read().decode(errors="replace").splitlines()
        head = f.read(TRANSCRIPT_EDGE).decode(errors="replace").splitlines()[:-1]
        f.seek(size - TRANSCRIPT_EDGE)
        tail = f.read().decode(errors="replace").splitlines()[1:]
    return head + tail


def read_transcript(path: Path) -> dict:
    """Claude Code: folder, branch and title of a projects/*/<id>.jsonl."""
    info = {"cwd": "", "branch": "", "title": "", "remote": ""}
    with contextlib.suppress(OSError):
        for line in transcript_lines(path):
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
    commands: tuple[str, ...] = ()  # where our "sync-memory" command file goes, if the tool has one
    direct: tuple[str, ...] = ("-h", "--help", "-v", "-V", "--version")  # args that skip tmux
    subcommands: tuple[str, ...] = ()  # first args that are not an interactive session (skip tmux)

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
            commands=("commands/sync-memory.md",),
            direct=("-p", "--print", "-h", "--help", "-v", "--version"),
            subcommands=("mcp", "config", "update", "doctor", "install", "setup-token", "plugin", "migrate-installer"),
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
            # No commands: Codex 0.174 has no ~/.codex/prompts custom prompts
            # (they gave way to skills), so there is nowhere to put one.
            direct=("-h", "--help", "-V", "--version"),
            subcommands=(
                "exec",
                "e",
                "login",
                "logout",
                "mcp",
                "mcp-server",
                "app-server",
                "completion",
                "apply",
                "a",
                "debug",
                "sandbox",
                "features",
                "cloud",
                "help",
            ),
        ),
        Tool(
            "gemini",
            "Gemini CLI",
            ("gemini",),
            ".gemini",
            "GEMINI.md",
            memory=("GEMINI.md",),
            never=("settings.json", "google_accounts.json", "installation_id", "tmp"),
            direct=("-p", "--prompt", "-h", "--help", "-v", "--version"),
            subcommands=("mcp", "extensions"),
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
        if rel in tool.commands and COMMAND_TAG in file_text(p):
            return  # our own command file: each machine writes its own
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
            "-o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=4"
        )
        # One connection for a sync's fetch and push, kept a minute for the
        # syncs that follow while the AI works: each new one costs a handshake.
        runtime = os.environ.get("XDG_RUNTIME_DIR", "")
        folder = Path(runtime) if runtime and os.path.isdir(runtime) else state_dir()
        control = folder / "multiplex-ssh-%C"
        if len(str(control)) + 40 < 100:  # sockets have a short path limit
            env["GIT_SSH_COMMAND"] += (
                f" -o ControlMaster=auto -o ControlPath={shlex.quote(str(control))} -o ControlPersist=60"
            )
    return env


# A first upload carries every session there is (hundreds of MB): a fetch or
# push gets this long, while the keepalives above end a link that has died.
TRANSFER_TIMEOUT = 30 * 60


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


# The hub's branch. Not main: GitHub counts commits on a repository's default
# branch as the owner's contributions, and the backups are not their work.
HUB_BRANCH = "memory"
HUB_REF = f"origin/{HUB_BRANCH}"
# Hubs made before HUB_BRANCH kept the memory on main; the first sync carries
# it over to HUB_BRANCH and leaves main alone.
OLD_BRANCH = "main"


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


def fetch_hub(cfg: dict, timeout: int) -> str | None:
    """Fetches the hub into HUB_REF in one round trip and returns its branch:
    HUB_BRANCH, else an old hub's main (one more trip, once), else None for
    an empty remote."""
    if not cfg.get("remote"):
        return None
    for branch in (HUB_BRANCH, OLD_BRANCH):
        proc = git(cfg, "fetch", "-q", "origin", f"+refs/heads/{branch}:refs/remotes/{HUB_REF}", check=False, timeout=timeout)
        if proc.returncode == 0:
            return branch
        if "couldn't find remote ref" not in proc.stderr:
            raise SyncError(f"git fetch: {proc.stderr.strip() or 'failed'}")
    return None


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
            for p in root.rglob("*"):
                if p.is_file():
                    found.add(key_of(f"{tool.id}/{p.relative_to(root).as_posix()}"))
    return found


# Sessions go into the hub in compressed pieces: a session only ever grows at
# its end, so its finished pieces never change again and a sync uploads only
# the last, small one. (One file packed whole would be a new 40 MB upload at
# every turn, and could pass GitHub's 100 MB file limit.) Memory stays plain,
# so its history reads as text.
PARTS = ".parts"
PART_SIZE = 4 * 1024 * 1024
PART_NAME = re.compile(r"(.+)\.parts/[0-9]{4}\.gz")
OLD_PACKED = ".gz"  # agent 1.4.0 packed a session whole


def parts_dir(path: str) -> Path:
    return repo_dir() / (path + PARTS)


def key_of(name: str) -> str:
    """The hub path a file of the hub's working tree belongs to."""
    m = PART_NAME.fullmatch(name)
    if m and is_session_file(m.group(1)):
        return m.group(1)
    if name.endswith(OLD_PACKED) and is_session_file(name[: -len(OLD_PACKED)]):
        return name[: -len(OLD_PACKED)]
    return name


def stored_names(path: str) -> tuple[str, ...]:
    """Every name [path] may have in the hub's working tree."""
    if is_session_file(path):
        return (path, path + OLD_PACKED, path + PARTS)
    return (path,)


def unpack(data: bytes | None) -> bytes | None:
    if data is None:
        return None
    try:
        return gzip.decompress(data)
    except (OSError, EOFError, ValueError):
        return None


def pack(data: bytes) -> bytes:
    # mtime=0: the same piece packs to the same bytes, so git sees no change.
    return gzip.compress(data, compresslevel=6, mtime=0)


def same_piece(target: Path, piece: bytes) -> bool:
    """Whether the packed file holds [piece], by the checksum and length in
    its gzip trailer: no need to unpack it."""
    try:
        with target.open("rb") as f:
            if f.seek(0, os.SEEK_END) < 18:
                return False
            f.seek(-8, os.SEEK_END)
            trailer = f.read(8)
    except OSError:
        return False
    crc, size = int.from_bytes(trailer[:4], "little"), int.from_bytes(trailer[4:], "little")
    return crc == zlib.crc32(piece) and size == len(piece) & 0xFFFFFFFF


def part_files(path: str) -> list[Path]:
    folder = parts_dir(path)
    return sorted(p for p in folder.glob("*.gz") if PART_NAME.fullmatch(f"{path}{PARTS}/{p.name}")) if folder.is_dir() else []


def read_hub(path: str) -> bytes | None:
    """[path]'s bytes in the hub's working tree, unpacked. Hubs written by
    older agents hold a session plain, or packed whole."""
    if is_session_file(path):
        parts = part_files(path)
        if parts:
            pieces = [unpack(file_bytes(p)) for p in parts]
            return None if any(x is None for x in pieces) else b"".join(pieces)
        whole = unpack(file_bytes(repo_dir() / (path + OLD_PACKED)))
        if whole is not None:
            return whole
    return file_bytes(repo_dir() / path)


def write_hub(path: str, data: bytes | None) -> bool:
    """Puts [data] in the hub at [path]; a session in pieces, writing only
    the pieces whose content changed."""
    if data is None:
        return False
    if not is_session_file(path):
        return write_if_changed(data, repo_dir() / path)
    changed = False
    for old in (repo_dir() / path, repo_dir() / (path + OLD_PACKED)):
        with contextlib.suppress(FileNotFoundError):
            old.unlink()
            changed = True
    folder = parts_dir(path)
    pieces = [data[i : i + PART_SIZE] for i in range(0, len(data), PART_SIZE)] or [b""]
    for i, piece in enumerate(pieces):
        target = folder / f"{i:04d}.gz"
        if not same_piece(target, piece):
            write_if_changed(pack(piece), target)
            changed = True
    for extra in part_files(path)[len(pieces) :]:
        extra.unlink()
        changed = True
    return changed


def remove_hub(path: str) -> None:
    for name in stored_names(path):
        target = repo_dir() / name
        if target.is_dir():
            shutil.rmtree(target, ignore_errors=True)
        else:
            with contextlib.suppress(FileNotFoundError):
                target.unlink()


def pack_sessions(cfg: dict, hub: set[str]) -> int:
    """Puts sessions an older agent left plain or packed whole into pieces."""
    packed = 0
    for path in hub:
        if is_session_file(path) and not part_files(path):
            if write_hub(path, read_hub(path)):
                packed += 1
    return packed


# What the files were when the hub last matched them: size and change time
# per hub path. A sync reads only files whose size or time differ.
def scan_path() -> Path:
    return state_dir() / "scan.json"


def load_scan() -> dict[str, list[int]]:
    with contextlib.suppress(OSError, ValueError, TypeError):
        data = json.loads(scan_path().read_text())
        if isinstance(data, dict) and data.get("v") == 1 and isinstance(data.get("files"), dict):
            return data["files"]
    return {}


def save_scan(files: dict[str, list[int]]) -> None:
    write_atomic(scan_path(), json.dumps({"v": 1, "files": files}))


def file_sig(p: Path) -> list[int] | None:
    try:
        st = p.stat()
    except OSError:
        return None
    return [st.st_size, st.st_mtime_ns]


# The hub commit last applied here, so the next sync applies only what
# changed since; a change of tools or of the sessions switch applies all.
def applied_path() -> Path:
    return state_dir() / "applied.json"


def apply_scope(cfg: dict) -> str:
    return json.dumps([sorted(t.id for t in enabled_tools(cfg)), bool(cfg.get("sessions"))])


def load_applied(cfg: dict) -> str | None:
    with contextlib.suppress(OSError, ValueError, TypeError, KeyError):
        data = json.loads(applied_path().read_text())
        if data["scope"] == apply_scope(cfg):
            return data["rev"]
    return None


def save_applied(cfg: dict, rev: str) -> None:
    write_atomic(applied_path(), json.dumps({"rev": rev, "scope": apply_scope(cfg)}))


def changed_since(cfg: dict, rev: str | None) -> set[str] | None:
    """Hub paths changed between [rev] and HEAD; None when that is unknown."""
    if not rev:
        return None
    proc = git(cfg, "diff", "--name-only", "-z", "--no-renames", rev, "HEAD", "--", check=False)
    if proc.returncode != 0:
        return None
    return {key_of(n) for n in proc.stdout.split("\0") if n}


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
    branch = fetch_hub(cfg, TRANSFER_TIMEOUT) if remote else None
    if branch:
        if not has_commits(cfg):
            git(cfg, "reset", "-q", "--hard", HUB_REF)
    work = repo_dir()
    prefixes = enabled_prefixes(cfg)
    # Only the enabled tools' files: a disabled tool's files stay in the hub.
    manifest = {p for p in load_manifest() if p.startswith(prefixes)}

    # 1. What changed here goes into a commit. Files whose size and time
    # match the last sync are not read.
    local = local_files(cfg)
    scan = load_scan()
    seen: dict[str, list[int]] = {}
    written: set[str] = set()  # the hub now holds exactly the local file
    in_hub = hub_files(cfg)
    changed = pack_sessions(cfg, in_hub)
    for path, src in local.items():
        sig = file_sig(src)
        if sig is None:
            continue
        seen[path] = sig
        if scan.get(path) == sig and path in in_hub:
            continue
        written.add(path)
        if write_hub(path, hub_bytes(path, src)):
            changed += 1
            if is_session_file(path):
                write_session_meta(cfg, path, src)
    in_hub = hub_files(cfg)
    for path in manifest - set(local):
        if path in in_hub and wanted_locally(path, cfg):
            # It was here last time and is gone now: deleted on this machine.
            remove_hub(path)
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
    if remote and git(cfg, "rev-parse", "--verify", "-q", HUB_REF, check=False).returncode == 0:
        before = git(cfg, "rev-parse", "HEAD").stdout.strip()
        merge = git(cfg, "merge", "-q", "--no-edit", "-X", "theirs", HUB_REF, check=False)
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
            diff = {key_of(n) for n in git(cfg, "diff", "--name-only", "-z", before, after).stdout.split("\0") if n}
            written -= diff  # another machine changed it too: apply the merged copy
            result["pulled"] = len([d for d in diff if d.startswith((*prefixes, "shared/"))])

    # 3. Apply the hub to this machine: only what changed since last time.
    head = git(cfg, "rev-parse", "HEAD", check=False).stdout.strip()
    only = changed_since(cfg, load_applied(cfg))
    if only is not None:
        only -= {p for p in written if not is_instructions(p)}
    result["applied"], result["deleted"] = apply_hub(cfg, manifest, local, only=only, scan=seen)
    save_scan(seen)
    if head:
        save_applied(cfg, head)

    # 4. Share.
    if push and remote and has_commits(cfg):
        ahead = git(cfg, "rev-list", "--count", f"{HUB_REF}..HEAD", check=False)
        # An old hub has no HUB_BRANCH yet: push to make it, even with nothing new.
        needs = branch != HUB_BRANCH or ahead.returncode != 0 or ahead.stdout.strip() != "0"
        if needs:
            proc = git(cfg, "push", "-q", "origin", f"HEAD:{HUB_BRANCH}", check=False, timeout=TRANSFER_TIMEOUT)
            if proc.returncode != 0:
                raise SyncError("push rejected: " + (proc.stderr.strip() or "unknown"))
    return result


def apply_hub(
    cfg: dict,
    manifest: set[str],
    local: dict[str, Path],
    only: set[str] | None = None,
    scan: dict[str, list[int]] | None = None,
) -> tuple[int, int]:
    """Makes the enabled tools' folders match the hub's working tree: copies
    what differs, deletes what left the hub since the last sync, and writes
    the shared memory into every instruction file. With [only], just those
    hub paths are compared and copied. [scan] gets the new size and time of
    every file written here. Returns (applied, deleted)."""
    work = repo_dir()
    hub = hub_files(cfg)
    shared = norm_text(file_text(work / SHARED_FILE))
    applied = deleted = 0
    for path in hub if only is None else hub & only:
        if not is_instructions(path) and wanted_locally(path, cfg):
            dst = hub_to_local(path)
            if write_if_changed(read_hub(path), dst):
                applied += 1
            if scan is not None and (sig := file_sig(dst)) is not None:
                scan[path] = sig
    for path in (manifest & set(local)) - hub:
        # Was in the hub last time and is gone now: delete here too.
        if not is_instructions(path):
            with contextlib.suppress(OSError):
                hub_to_local(path).unlink()
                deleted += 1
            if scan is not None:
                scan.pop(path, None)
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
        if scan is not None and path in scan and (sig := file_sig(dst)) is not None:
            scan[path] = sig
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
    if git(cfg, "rev-parse", "--verify", "-q", HUB_REF, check=False).returncode == 0:
        return HUB_REF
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
            fetch_hub(cfg, 45)


def parse_log(raw: str) -> list[dict]:
    """Parses `git log -z --name-status` with the format below."""
    versions = []
    for record in raw.split("\x1e")[1:]:
        parts = record.split("\0")
        rev, ctime, author, subject = (parts[0].split("\x1f") + ["", "", "", ""])[:4]
        names = [p.lstrip("\n") for p in parts[1:]]
        files: dict[str, str] = {}
        for i in range(0, len(names) - 1, 2):
            change, path = names[i], key_of(names[i + 1])
            if not change or path in HUB_NOISE:
                continue
            kind = change[0] if change[0] in "AD" else "M"
            # A session's pieces count as one file: added or deleted only if all were.
            files[path] = kind if files.get(path, kind) == kind else "M"
        m = MACHINE_IN_MESSAGE.match(subject)
        versions.append(
            {
                "rev": rev,
                "short": rev[:7],
                "time": int(ctime or 0),
                "machine": m.group(1) if m else author,
                "message": subject,
                "files": [{"path": p, "change": c} for p, c in files.items()],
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


def session_at(cfg: dict, rev: str, path: str) -> bytes | None:
    """A session as it was at [rev]: its pieces joined, or an older agent's copy."""

    def blob(name: str) -> bytes | None:
        proc = subprocess.run(
            ["git", "-C", str(repo_dir()), "cat-file", "blob", f"{rev}:{name}"],
            env=git_env(cfg), capture_output=True, timeout=60,
        )
        return proc.stdout if proc.returncode == 0 else None

    names = git(cfg, "ls-tree", "-r", "-z", "--name-only", rev, "--", path + PARTS, check=False).stdout
    parts = sorted(n for n in names.split("\0") if PART_NAME.fullmatch(n))
    if parts:
        pieces = [unpack(blob(n)) for n in parts]
        return None if any(p is None for p in pieces) else b"".join(pieces)
    whole = unpack(blob(path + OLD_PACKED))
    return whole if whole is not None else blob(path)


def cmd_show(cfg: dict, rev: str, path: str) -> dict:
    check_rev(rev)
    check_path(path, history_roots(cfg))
    if not history_ready(cfg):
        raise SyncError("There is no memory history on this computer yet.")
    full = resolve_rev(cfg, rev)
    if is_session_file(path):
        data = session_at(cfg, full, path)
        text, truncated = capped((data or b"").decode(errors="replace"))
        return {"ok": True, "rev": full, "path": path, "text": text, "exists": data is not None, "truncated": truncated, "diff": ""}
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
    paths = tuple(n for p in paths for n in stored_names(p))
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
        # Fast and synchronous: only notes in the live registry that a turn began.
        "UserPromptSubmit": [{"hooks": [{"type": "command", "command": hook_command("prompt"), "timeout": 10}]}],
        "Stop": [{"hooks": [{"type": "command", "command": hook_command("stop"), "async": True}]}],
        "PreToolUse": [
            {
                "matcher": "AskUserQuestion",
                "hooks": [{"type": "command", "command": hook_command("ask"), "timeout": 15}],
            }
        ],
        # Picked in the terminal: back to working.
        "PostToolUse": [{"matcher": "AskUserQuestion", "hooks": [{"type": "command", "command": hook_command("answered"), "timeout": 10}]}],
        "PermissionRequest": [{"hooks": [{"type": "command", "command": hook_command("permission"), "timeout": 15}]}],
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
    res = {"codex_notify": set_codex_notify("codex" in ids), "sync_command": install_commands(cfg)}
    if "claude" not in ids:
        with contextlib.suppress(ValueError):
            res.update(uninstall_claude_hooks())
        return res
    res.update(install_claude_hooks(cfg))
    return res


def uninstall_hooks() -> dict:
    set_codex_notify(False)
    remove_commands()
    set_rc_blocks(None)
    return uninstall_claude_hooks()


# A "sync-memory" command in the tools that have user commands, so the AI
# can be asked to sync from inside a session (Claude Code: /sync-memory).
# The file is ours only while it carries COMMAND_TAG: a user's file of the
# same name is never replaced or removed. Ours is not synced through the hub:
# it names this machine's agent by its full path, and each machine's setup
# writes (and uninstall removes) its own copy, so removing it on one machine
# cannot delete it everywhere.
COMMAND_TAG = "multiplex-agent command"


def command_text() -> str:
    agent = shlex.quote(str(agent_path()))
    return (
        "---\n"
        "description: Sync AI memory with your other computers now (Multiplex)\n"
        f"allowed-tools: Bash({agent} sync)\n"
        "---\n"
        f"<!-- {COMMAND_TAG}: added by Multiplex; `multiplex-agent uninstall` removes it -->\n"
        f"Run `{agent} sync` with the Bash tool. It prints one line of JSON. Then report the result to me\n"
        'in one line: when "ok" is true, say the memory is in sync and how many files were pushed,\n'
        'pulled and applied ("skipped" means sync is off or another sync is running); otherwise say\n'
        'it failed and quote "error". Do nothing else.\n'
    )


def command_paths(tools) -> list[Path]:
    return [t.dir() / rel for t in tools for rel in t.commands]


def install_commands(cfg: dict) -> bool:
    """Writes our command file for the enabled tools (never over a user's own
    file) and removes it from the others. Returns whether one is in place."""
    enabled = enabled_tools(cfg)
    placed = False
    for path in command_paths(enabled):
        if path.exists() and COMMAND_TAG not in file_text(path):
            continue
        write_if_changed(command_text().encode(), path)
        placed = True
    for path in command_paths(t for t in TOOLS.values() if t not in enabled):
        if path.is_file() and COMMAND_TAG in file_text(path):
            path.unlink()
    return placed


def remove_commands() -> None:
    for path in command_paths(TOOLS.values()):
        if path.is_file() and COMMAND_TAG in file_text(path):
            path.unlink()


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
    update_shell_rc(bool(cfg.get("root")))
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
    update_shell_rc(False)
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
    last = event.get("last-assistant-message")
    if cfg.get("tmux"):
        live_event(
            "codex",
            "codex-turn",
            session_id=str(event.get("thread-id") or ""),
            cwd=str(event.get("cwd") or ""),
            last_reply=last if isinstance(last, str) else None,
        )
    if last:  # before the sync, so the phone hears at once
        finished(cfg, "codex", str(event.get("thread-id", "")), str(event.get("cwd", "")), last)
    if cfg.get("sync"):
        do_sync(cfg, push=True, wait=False)


def codex_notify_installed() -> bool:
    return NOTIFY_TAG in file_text(codex_config())


def write_root_helpers() -> None:
    """sudo asks the phone for the password. Without a terminal (an AI's
    shell, through BASH_ENV) it always asks the phone; in a terminal (your
    shells, through ~/.bashrc) only while a phone is watching, and otherwise
    asks you to type the password as usual."""
    agent = shlex.quote(str(agent_path()))
    askpass = shlex.quote(str(base_dir() / "askpass"))
    write_atomic(base_dir() / "askpass", f'#!/bin/sh\nexec {agent} askpass "$@"\n', mode=0o755)
    write_atomic(
        base_dir() / "bash_env",
        "# Added by Multiplex: sudo asks the phone for your fingerprint.\n"
        "sudo() {\n"
        '  case " $* " in *" -S "*|*" --stdin "*|*" -A "*|*" --askpass "*) command sudo "$@"; return;; esac\n'
        f"  if [ -t 0 ] && ! {agent} askpass --ready 2>/dev/null; then command sudo \"$@\"\n"
        f'  else SUDO_ASKPASS={askpass} command sudo -A "$@"; fi\n'
        "}\n",
    )


SHELL_RC_START = "# >>> multiplex: sudo asks the phone >>>"
SHELL_RC_END = "# <<< multiplex: sudo asks the phone <<<"


def shell_rc() -> Path:
    return home() / ".bashrc"


def update_shell_rc(root: bool) -> None:
    """Lets sudo in your own terminals ask the phone while root is on, and
    takes that out again when it is off."""
    path = shell_rc()
    if path.is_symlink():
        path = path.resolve()
    before = file_text(path)
    ours = re.compile(r"\n*" + re.escape(SHELL_RC_START) + r".*?" + re.escape(SHELL_RC_END) + r"\n?", re.S)
    text = before
    if ours.search(text):
        text = ours.sub("\n", text).rstrip("\n")
        text = text + "\n" if text.strip() else ""
    if root:
        source = shlex.quote(str(base_dir() / "bash_env"))
        text = (text.rstrip("\n") + "\n\n" if text.strip() else "") + (
            f"{SHELL_RC_START}\n[ -f {source} ] && . {source}\n{SHELL_RC_END}\n"
        )
    if text != before:
        mode = path.stat().st_mode & 0o777 if path.exists() else 0o644
        write_atomic(path, text, mode=mode)


# ---------------------------------------------------------------------------
# sudo's own rules: skip the laptop's fingerprint reader while the phone can
# approve. On Omarchy, sudo waits 30 seconds on the reader before it asks for
# the password (and so the phone). One rule in /etc/pam.d/sudo, before the
# others, skips the reader while root is on and a phone is watching; if the
# check fails for any reason, sudo works as before. Needs root to change, so
# the phone installs it with the root password it keeps (`root-pam enable`).

PHONE_READY = """#!/bin/sh
# Added by Multiplex: succeeds while PAM_USER's phone can approve sudo,
# so sudo skips the laptop's fingerprint reader and asks the phone.
user=${PAM_USER:-${1:-}}
[ -n "$user" ] || exit 1
home=$(getent passwd "$user" | cut -d: -f6)
[ -n "$home" ] || exit 1
cfg="$home/.config/multiplex/agent.json"
grep -Eq '"root": *true' "$cfg" 2>/dev/null || exit 1
# Off, or only while the screen is locked: keep the reader.
grep -Eq '"relay": *"(off|locked)"' "$cfg" && exit 1
[ -n "$(find "$home/.local/state/multiplex/phone.seen" -newermt '-45 seconds' 2>/dev/null)" ]
"""


def pam_file() -> Path:
    return Path(os.environ.get("MULTIPLEX_PAM_FILE") or "/etc/pam.d/sudo")


def pam_check() -> Path:
    return Path(os.environ.get("MULTIPLEX_PAM_CHECK") or "/usr/local/lib/multiplex/phone-ready")


def pam_installed() -> bool:
    return str(pam_check()) in file_text(pam_file()) and pam_check().exists()


def pam_uninstall() -> dict:
    path, check = pam_file(), pam_check()
    text = file_text(path)
    if str(check) in text:
        write_atomic(path, "".join(l for l in text.splitlines(True) if str(check) not in l))
    with contextlib.suppress(FileNotFoundError):
        check.unlink()
    return {"ok": True, "root_pam": False}


def pam_install() -> dict:
    """Adds the rule before sudo's first auth line. On success it skips the
    auth lines before the password (the reader, and Omarchy's lid check)."""
    pam_uninstall()
    path, check = pam_file(), pam_check()
    lines = file_text(path).splitlines(True)
    first, skip = None, 0
    for i, line in enumerate(lines):
        words = line.split()
        if not words or words[0] != "auth":
            continue
        if "include" in words[1:2] or "substack" in words[1:2]:
            break
        first = i if first is None else first
        skip += 1
    if first is None:
        return {"ok": True, "root_pam": False, "note": f"nothing to skip in {path}"}
    write_atomic(check, PHONE_READY, mode=0o755)
    lines.insert(first, f"auth      [success={skip} default=ignore] pam_exec.so quiet {check}\n")
    write_atomic(path, "".join(lines))
    return {"ok": True, "root_pam": True}


def root_password_file() -> Path:
    return state_dir() / "root.in"


def pam_enable() -> dict:
    """Run as the user: installs the rule through sudo, with the root
    password the phone left in a private file (deleted at once)."""
    if pam_installed():
        return {"ok": True, "root_pam": True}
    path = root_password_file()
    try:
        password = path.read_text().rstrip("\n")
    except OSError:
        return {"ok": False, "error": "no root password was given"}
    finally:
        with contextlib.suppress(OSError):
            path.unlink()
    # MULTIPLEX_SUDO: tests use a stand-in, never the real sudo.
    sudo = os.environ.get("MULTIPLEX_SUDO") or "sudo"
    cmd = [sudo, "-S", "-k", "-p", "", "--", sys.executable, str(agent_path()), "root-pam", "install"]
    try:
        proc = subprocess.run(cmd, input=password + "\n", capture_output=True, text=True, timeout=90)
    except (OSError, subprocess.SubprocessError) as e:
        return {"ok": False, "error": str(e)}
    if proc.returncode != 0:
        why = proc.stderr.strip().splitlines()
        return {"ok": False, "error": why[-1] if why else f"sudo failed ({proc.returncode})"}
    return {"ok": True, "root_pam": pam_installed()}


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
    if kind != "notice":
        req["pid"] = os.getpid()  # the process waiting for the answer
    inbox_dir().mkdir(parents=True, exist_ok=True)
    os.chmod(inbox_dir(), 0o700)
    write_atomic(inbox_dir() / f"{req['id']}.json", json.dumps(req), mode=0o600)
    return req


def wait_answer(cfg: dict, req_id: str, poll: float = 0.25, alive=lambda: True) -> dict | None:
    """Waits for the phone's answer. Gives up (None) when the phone stops
    watching, whoever asked is gone (`alive`), or the time is up, so the
    question falls back to the terminal."""
    ans = inbox_dir() / f"{req_id}.answer"
    deadline = time.time() + int(cfg.get("wait", 540))
    try:
        while time.time() < deadline and alive():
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


# A finished turn's notice: the reply with its lines kept (the phone shows
# about this much expanded), and the project it was in.
FINISHED_CHARS = 1500


def finished_path() -> Path:
    return state_dir() / "finished.json"


def ai_notice(cfg: dict, tool: str, session_id: str, cwd: str, what: str, body: str, kind: str) -> None:
    """A notice about one AI session: tapping it on the phone opens that
    session's terminal. The title is short and project first: a phone cuts
    a long title off at its end."""
    name = {"claude": "Claude"}.get(tool) or (TOOLS[tool].label if tool in TOOLS else tool)
    project = os.path.basename(cwd.rstrip("/")) if cwd else ""
    notice(
        cfg,
        (f"{project} · " if project else "") + f"{name} {what}",
        body,
        agent=tool,
        type=kind,
        session_id=session_id,
        cwd=portable_path(cwd) if cwd else "",
        project=project,
    )
    remember_notice(("" if kind == "finished" else "ask:") + session_id)


def finished(cfg: dict, tool: str, session_id: str, cwd: str, reply: str) -> None:
    ai_notice(cfg, tool, session_id, cwd, "finished", clip(reply, FINISHED_CHARS), "finished")


def remember_notice(key: str) -> None:
    """Notes when a notice for [key] went out (a session id once finished,
    "ask:" and the id once it asked), so Claude's own notice about the same
    moment is not sent as well."""
    session_id = key.split(":", 1)[-1]
    if session_id:
        seen = {}
        with contextlib.suppress(OSError, ValueError):
            seen = json.loads(finished_path().read_text())
        if not isinstance(seen, dict):
            seen = {}
        with contextlib.suppress(OSError):
            now = time.time()
            seen = {k: v for k, v in seen.items() if now - v < 600}
            seen[key] = now
            write_atomic(finished_path(), json.dumps(seen))


def recently_finished(session_id: str, within: float = 300) -> bool:
    """Whether a finished notice for [session_id] went out lately: Claude's
    "waiting for your input" a minute later says nothing new."""
    with contextlib.suppress(OSError, ValueError, TypeError):
        when = json.loads(finished_path().read_text()).get(session_id)
        return bool(session_id) and when is not None and time.time() - when < within
    return False


def clip(text: str, n: int) -> str:
    """[text] with its lines kept: blank runs squeezed, cut at a line or word."""
    text = re.sub(r"\n{3,}", "\n\n", str(text).replace("\r\n", "\n")).strip()
    if len(text) <= n:
        return text
    cut = text[: n - 1]
    for sep in ("\n", " "):
        at = cut.rfind(sep)
        if at > n * 0.6:
            cut = cut[:at]
            break
    return cut.rstrip() + "…"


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


def question_text(questions: list) -> str:
    """Claude's questions with their choices, for a notice."""
    parts = []
    for q in questions:
        if not isinstance(q, dict):
            continue
        lines = [str(q.get("question", "")).strip()]
        lines += [f"• {o.get('label', '')}" for o in q.get("options") or [] if isinstance(o, dict) and o.get("label")]
        parts.append("\n".join(line for line in lines if line))
    return clip("\n\n".join(p for p in parts if p), FINISHED_CHARS)


def hook_ask(cfg: dict, event: dict) -> None:
    """Claude asks something with choices: the phone hears of it, and the
    choices stay in the terminal, where they are picked (tapping the notice
    opens that terminal on the phone). Never holds Claude up."""
    questions = (event.get("tool_input") or {}).get("questions") or []
    if not questions or not relay_active(cfg):
        return None
    ai_notice(cfg, "claude", str(event.get("session_id") or ""), str(event.get("cwd") or ""), "asks you", question_text(questions), "question")
    return None


def hook_permission(cfg: dict, event: dict) -> None:
    """Claude wants a permission: the same as a question, the terminal asks."""
    if not relay_active(cfg):
        return None
    tool = event.get("tool_name", "")
    data = event.get("tool_input") or {}
    lines = [str(data.get("description") or "").strip(), f"{tool}: {short(describe_tool(tool, data), 600)}"]
    body = "\n".join(line for line in lines if line)
    ai_notice(cfg, "claude", str(event.get("session_id") or ""), str(event.get("cwd") or ""), "needs permission", body, "permission")
    return None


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


def cmd_askpass(cfg: dict, prompt: str, ready: bool = False) -> int:
    if ready:
        # Asked by sudo in a terminal: use the phone only if it is watching now.
        return 0 if cfg.get("root") and relay_active(cfg) else 1
    if not cfg.get("root") or not phone_checks_in(cfg):
        sys.stderr.write("multiplex: no phone is watching to approve root\n")
        return 1
    # Stopped (sudo given up, Ctrl-C), it still takes its request away.
    signals = (signal.SIGTERM, signal.SIGHUP, signal.SIGINT)
    before = {sig: signal.signal(sig, lambda *_: sys.exit(1)) for sig in signals}
    sudo_pid = os.getppid()
    try:
        req = new_request(cfg, "sudo", prompt=prompt, command=sudo_command(), user=os.environ.get("USER", ""))
        answer = wait_answer(cfg, req["id"], alive=lambda: os.getppid() == sudo_pid)
    finally:
        for sig, handler in before.items():
            signal.signal(sig, handler)
    if not answer or not answer.get("password"):
        return 1
    sys.stdout.write(answer["password"] + "\n")
    return 0


def hook_event(cfg: dict, name: str) -> int:
    event = read_stdin_json()
    result = None
    sid, cwd = str(event.get("session_id") or ""), str(event.get("cwd") or "")
    # The live registry is kept only with tmux on (the user's opt-in to messages from the phone).
    live = live_event if cfg.get("tmux") else lambda *a, **k: None
    if name == "session-start":
        live("claude", "start", session_id=sid, cwd=cwd)
        if cfg.get("sync") and cfg.get("remote"):
            do_sync(cfg, push=False, wait=False)
    elif name == "prompt":
        live("claude", "prompt", session_id=sid, cwd=cwd)
    elif name == "stop":
        if cfg.get("tmux") and not event.get("stop_hook_active"):
            reply = event.get("last_assistant_message")
            if not isinstance(reply, str) or not reply:
                reply = last_assistant_text(str(event.get("transcript_path") or ""))
            live("claude", "stop", session_id=sid, cwd=cwd, last_reply=reply)
        last = event.get("last_assistant_message")
        if last and not event.get("stop_hook_active"):  # before the sync, so the phone hears at once
            finished(cfg, "claude", sid, str(event.get("cwd", "")), last)
        if cfg.get("sync"):
            do_sync(cfg, push=True, wait=False)
    elif name in ("ask", "permission"):
        live("claude", "asking", session_id=sid, cwd=cwd)
        hook_ask(cfg, event) if name == "ask" else hook_permission(cfg, event)
    elif name == "answered":
        live("claude", "answered", session_id=sid, cwd=cwd)
    elif name == "notify":
        # idle_prompt: Claude waits for the next prompt; the others want an answer.
        idle = event.get("notification_type") == "idle_prompt"
        live("claude", "idle" if idle else "asking", session_id=sid, cwd=cwd)
        if idle and recently_finished(sid):
            return 0  # the "finished" notice already said so
        if not idle and recently_finished("ask:" + sid, within=120):
            return 0  # the question's own notice already said so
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


def process_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except OSError:
        pass  # someone else's process: it exists
    return True


def inbox_items() -> list[dict]:
    """Open requests and notices. A request whose asker has died (sudo was
    stopped, a hook was killed) is taken away, so the phone never answers
    something nobody waits for."""
    items = []
    for p in sorted(inbox_dir().glob("*.json")):
        with contextlib.suppress(OSError, ValueError):
            item = json.loads(p.read_text())
            if isinstance(item.get("pid"), int) and not process_alive(item["pid"]):
                p.unlink()
                continue
            items.append(item)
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
    scanned = load_scan()  # sessions whose hub copy matched them at the last sync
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
                found[sid].get("updated", 0) >= mtime or (scanned.get(path) == file_sig(t) or read_hub(path) == file_bytes(t))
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
    for path in sorted(hub_files({"tools": [tool.id]})):
        found = split_hub(path)
        if found and found[0] is tool and is_session_file(path) and session_id_of(tool, Path(path)) == sid:
            dst = hub_to_local(path)
            write_if_changed(read_hub(path), dst)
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
# Shared memory from the phone: read and replace shared/MEMORY.md directly.

SHARED_CAP = 256 * 1024


def cmd_shared_get(cfg: dict) -> dict:
    return {"ok": True, "text": file_text(repo_dir() / SHARED_FILE)}


def cmd_shared_set(cfg: dict, text: str) -> dict:
    """Replaces the shared memory with `text` (empty ends it) as one commit,
    pushes it, and mirrors it into every enabled tool's instruction file."""
    if not cfg.get("sync"):
        return {"ok": False, "error": "Memory sync is off on this computer; turn it on to edit shared memory."}
    with sync_lock(wait=True):
        first = sync_locked(cfg)
        if not first.get("ok"):
            return first
        target = repo_dir() / SHARED_FILE
        new = norm_text(text)
        if new:
            write_if_changed(new.encode(), target)
        elif target.exists():
            target.unlink()
        git(cfg, "add", "-A", "--", "shared")
        if git(cfg, "diff", "--cached", "--name-only").stdout.strip():
            git(cfg, "commit", "-q", "-m", f"Shared memory from {cfg.get('machine')}")
        # Apply before syncing, or the sync would read the old blocks back in.
        prefixes = enabled_prefixes(cfg)
        apply_hub(cfg, {p for p in load_manifest() if p.startswith(prefixes)}, local_files(cfg))
        second = sync_locked(cfg)
        if not second.get("ok"):
            return second
        return {"ok": True, "rev": git(cfg, "rev-parse", "HEAD").stdout.strip()}


def read_stdin_text(cap: int) -> str:
    """UTF-8 text from stdin, at most `cap` bytes; ValueError otherwise."""
    data = sys.stdin.buffer.read(cap + 1)
    if len(data) > cap:
        raise ValueError(f"The text is too long (at most {cap // 1024} KB).")
    try:
        return data.decode("utf-8")
    except UnicodeDecodeError as e:
        raise ValueError("The text is not UTF-8.") from e


# ---------------------------------------------------------------------------
# Live AI sessions in tmux: see what a running AI is doing and send it the
# next message from the phone.
#
# With "tmux" on, the shell starts each AI tool inside a tmux session on our
# own server (`tmux -L multiplex`). Wherever a tool runs in tmux (ours or the
# user's own), its hooks keep an entry in the live registry, one file per
# pane: which tool, its process, the pane, and whether it is working,
# waiting for the next prompt, or asking something. `send` types a message
# into a waiting AI with a bracketed paste and Enter; `screen` reads the pane.

TMUX_SOCKET = "multiplex"
RC_START = "# >>> multiplex-agent tmux >>>"
RC_END = "# <<< multiplex-agent tmux <<<"
RC_RE = re.compile(rf"(?ms)^{re.escape(RC_START)}[^\n]*\n.*?^{re.escape(RC_END)}[^\n]*(?:\n|\Z)")
RC_FILES = (".bashrc", ".zshrc")
LIVE_STATES = ("working", "waiting", "asking")
REPLY_CAP = 2000
SEND_CAP = 32 * 1024
SCREEN_CAP = 64 * 1024
SEND_PAUSE = 0.2  # seconds between the paste and Enter, so the tool takes the paste in first
STALE = "The AI has moved on since you looked; check it again."


def live_dir() -> Path:
    return state_dir() / "live"


def tmux_conf_path() -> Path:
    return base_dir() / "tmux.conf"


def tmux_exit_dir() -> Path:
    return state_dir() / "tmux-exit"


@contextlib.contextmanager
def live_lock():
    live_dir().mkdir(parents=True, exist_ok=True)
    os.chmod(live_dir(), 0o700)
    fd = os.open(live_dir() / ".lock", os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


def live_key(socket_path: str, pane: str) -> str:
    """One entry per pane: its number plus a short hash of the tmux socket."""
    return f"p{pane.lstrip('%')}-{hashlib.sha1(socket_path.encode()).hexdigest()[:6]}"


def valid_key(key: str) -> bool:
    return isinstance(key, str) and re.fullmatch(r"p[0-9]{1,9}-[0-9a-f]{6}", key) is not None


def live_file(key: str) -> Path:
    return live_dir() / f"{key}.json"


def load_entry(key: str) -> dict | None:
    with contextlib.suppress(OSError, ValueError):
        entry = json.loads(live_file(key).read_text())
        return entry if isinstance(entry, dict) else None
    return None


def save_entry(entry: dict) -> None:
    write_atomic(live_file(entry["key"]), json.dumps(entry), mode=0o600)


def tmux(socket_path: str, *args: str, data: bytes | None = None, timeout: float = 5) -> subprocess.CompletedProcess:
    """A tmux command on the server at `socket_path` (never through a shell)."""
    return subprocess.run(
        ["tmux", "-S", socket_path, *args],
        input=data,
        capture_output=True,
        timeout=timeout,
    )


def socket_of(name_or_path: str) -> str:
    """The socket path of a server named like `tmux -L <name>`, or the path given."""
    if "/" in name_or_path:
        return name_or_path
    proc = subprocess.run(
        ["tmux", "-L", name_or_path, "display", "-p", "#{socket_path}"], capture_output=True, text=True, timeout=5
    )
    if proc.returncode == 0 and proc.stdout.strip():
        return proc.stdout.strip()
    tmpdir = os.environ.get("TMUX_TMPDIR") or "/tmp"
    return os.path.join(tmpdir, f"tmux-{os.getuid()}", name_or_path)


def env_pane() -> tuple[str, str] | None:
    """The tmux socket and pane this process runs in, from tmux's own variables."""
    tmux_var, pane = os.environ.get("TMUX", ""), os.environ.get("TMUX_PANE", "")
    if not tmux_var or not re.fullmatch(r"%[0-9]+", pane):
        return None
    return tmux_var.rsplit(",", 2)[0], pane


PANE_FORMAT = "\t".join(
    (
        "#{pane_id}",
        "#{pane_pid}",
        "#{pane_current_command}",
        "#{session_name}",
        "#{pane_tty}",
        "#{pane_current_path}",
    )
)


def pane_info(socket_path: str, pane: str) -> dict | None:
    """The pane, or None when it is gone. (tmux answers an unknown pane with
    an empty line, so the id is compared.)"""
    if not shutil.which("tmux"):
        return None
    try:
        proc = tmux(socket_path, "display", "-p", "-t", pane, PANE_FORMAT)
    except (OSError, subprocess.SubprocessError):
        return None
    parts = proc.stdout.decode(errors="replace").rstrip("\n").split("\t")
    if proc.returncode != 0 or len(parts) != 6 or parts[0] != pane:
        return None
    pane_id, pid, cmd, session, tty, path = parts
    return {
        "pane": pane_id,
        "pid": int(pid) if pid.isdigit() else 0,
        "cmd": cmd,
        "session": session,
        "tty": tty,
        "path": path,
    }


@dataclass(frozen=True)
class ProcStat:
    ppid: int
    pgrp: int
    tty_nr: int
    tpgid: int
    start: int


def proc_stat(pid: int) -> ProcStat | None:
    try:
        raw = Path(f"/proc/{pid}/stat").read_text()
    except (OSError, ValueError):
        return None
    f = raw[raw.rfind(")") + 2 :].split()
    try:
        return ProcStat(int(f[1]), int(f[2]), int(f[4]), int(f[5]), int(f[19]))
    except (IndexError, ValueError):
        return None


def tool_pid(pane_pid: int) -> int | None:
    """The AI tool's process, found from a hook it runs: the ancestor of this
    process that is the pane's own process or a child of it."""
    cur = os.getppid()
    for _ in range(40):
        if cur <= 1:
            return None
        if cur == pane_pid:
            return cur
        st = proc_stat(cur)
        if st is None:
            return None
        if st.ppid == pane_pid:
            return cur
        cur = st.ppid
    return None


def same_tty(tty_nr: int, tty_path: str) -> bool:
    try:
        rdev = os.stat(tty_path).st_rdev
    except OSError:
        return False
    major, minor = (tty_nr >> 8) & 0xFFF, (tty_nr & 0xFF) | ((tty_nr >> 12) & 0xFFF00)
    return (major, minor) == (os.major(rdev), os.minor(rdev))


def tool_alive(entry: dict, info: dict) -> bool:
    """Whether the pane still runs the tool in the foreground: the recorded
    process (same start time, so not a reused pid) in front on the pane's
    terminal; without a known process, the pane's command is the tool's."""
    pid, start = entry.get("pid"), entry.get("started")
    if isinstance(pid, int) and pid > 0 and Path("/proc/self/stat").exists():
        st = proc_stat(pid)
        return bool(st and st.start == start and st.pgrp == st.tpgid and same_tty(st.tty_nr, info["tty"]))
    tool = TOOLS.get(entry.get("tool", ""))
    return info["cmd"] in (*(tool.binaries if tool else ()), "node", "bun")


def live_event(
    tool_id: str,
    kind: str,
    *,
    session_id: str = "",
    cwd: str = "",
    last_reply: str | None = None,
    socket_name: str = "",
    pane: str = "",
) -> dict | None:
    """Notes what a tool running in tmux just did. A no-op outside tmux, and
    never raises: hooks call it."""
    try:
        return _live_event(tool_id, kind, session_id, cwd, last_reply, socket_name, pane)
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


def _live_event(tool_id, kind, session_id, cwd, last_reply, socket_name, pane) -> dict | None:
    where = (socket_of(socket_name), pane) if socket_name and pane else env_pane()
    if where is None:
        return None
    socket_path, pane = where
    info = pane_info(socket_path, pane)
    if info is None:
        return None
    pid = tool_pid(info["pid"]) if not socket_name else None
    st = proc_stat(pid) if pid else None
    key = live_key(socket_path, pane)
    now = int(time.time())
    with live_lock():
        entry = load_entry(key) or {}
        fresh = (
            not entry
            or kind == "launch"
            or entry.get("tool") != tool_id
            or (st is not None and (entry.get("pid"), entry.get("started")) not in ((pid, st.start), (None, None)))
        )
        if fresh:
            entry = {"key": key, "tool": tool_id, "state": "waiting", "turn": 0}
        entry.update(socket=socket_path, pane=pane, updated=now)
        if st is not None:
            entry.update(pid=pid, started=st.start)
        else:
            entry.setdefault("pid", None)
            entry.setdefault("started", None)
        if session_id:
            entry["session_id"] = session_id
        entry["cwd"] = cwd or entry.get("cwd") or info["path"]
        if kind == "start":
            entry["state"] = "waiting"
        elif kind == "prompt":
            # A message `send` typed was counted when it was sent.
            if entry.pop("pending", None) != entry["turn"]:
                entry["turn"] += 1
            entry["state"] = "working"
        elif kind in ("stop", "codex-turn"):
            if kind == "codex-turn" and not fresh and entry.pop("pending", None) != entry["turn"]:
                entry["turn"] += 1  # Codex has no prompt hook: a turn is counted when it ends
            entry["state"] = "waiting"
        elif kind == "asking":
            entry["state"] = "asking"
        elif kind == "answered":
            entry["state"] = "working"
        elif kind == "idle" and entry["state"] != "asking":
            entry["state"] = "waiting"
        if last_reply is not None and kind in ("stop", "codex-turn"):
            entry["last_reply"] = last_reply[:REPLY_CAP]
        save_entry(entry)
        return entry


def last_assistant_text(transcript: str, tail: int = 256 * 1024) -> str:
    """Claude Code: the text of the last assistant message, read from the end
    of the transcript only."""
    if not transcript:
        return ""
    try:
        with open(transcript, "rb") as f:
            f.seek(0, os.SEEK_END)
            f.seek(max(0, f.tell() - tail))
            lines = f.read().decode(errors="replace").splitlines()
    except OSError:
        return ""
    for line in reversed(lines):
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        msg = entry.get("message") if isinstance(entry, dict) and entry.get("type") == "assistant" else None
        content = msg.get("content") if isinstance(msg, dict) else None
        if isinstance(content, list):
            text = "\n".join(c.get("text", "") for c in content if isinstance(c, dict) and c.get("type") == "text")
            if text.strip():
                return text
    return ""


def attach_command(entry: dict, session: str) -> str:
    socket_path = entry["socket"]
    if os.path.basename(socket_path) == TMUX_SOCKET:
        return f"tmux -L {TMUX_SOCKET} attach -t {shlex.quote(session)}"
    return f"tmux -S {shlex.quote(socket_path)} attach -t {shlex.quote(session)}"


def checked_entry(key: str) -> tuple[dict, dict] | None:
    """The entry and its pane, or None, removing an entry whose pane is gone
    or no longer runs the tool. The caller holds the live lock."""
    entry = load_entry(key)
    if entry is None:
        return None
    info = pane_info(str(entry.get("socket", "")), str(entry.get("pane", "")))
    if info is None or not tool_alive(entry, info):
        with contextlib.suppress(OSError):
            live_file(key).unlink()
        return None
    return entry, info


def live_title(tool_id: str, sid: str) -> str:
    """A running AI's name, as Continue work shows it: the summary or first
    prompt of its session. Empty until it has one."""
    tool = TOOLS.get(tool_id)
    if not sid or tool is None or not tool.transcripts or tool.reader is None:
        return ""
    root = tool.dir()
    for t in root.glob(tool.transcripts) if root.is_dir() else []:
        if sid in t.name and session_id_of(tool, t) == sid:
            with contextlib.suppress(OSError, ValueError):
                return tool.reader(t).get("title", "")
            return ""
    with contextlib.suppress(OSError, ValueError, AttributeError):
        return str(json.loads((repo_dir() / "sessions" / f"{sid}.json").read_text()).get("title") or "")
    return ""


def cmd_live() -> dict:
    sessions = []
    if live_dir().is_dir():
        with live_lock():
            for p in sorted(live_dir().glob("*.json")):
                found = checked_entry(p.stem)
                if found is None:
                    continue
                entry, info = found
                sessions.append(
                    {
                        "key": entry["key"],
                        "tool": entry.get("tool"),
                        "session_id": entry.get("session_id", ""),
                        "cwd": portable_path(entry.get("cwd", "")),
                        "state": entry.get("state"),
                        "turn": entry.get("turn", 0),
                        "updated": entry.get("updated", 0),
                        "last_reply": entry.get("last_reply", ""),
                        "title": live_title(entry.get("tool") or "", entry.get("session_id", "")),
                        "attach": attach_command(entry, info["session"]),
                    }
                )
    sessions.sort(key=lambda s: s["updated"], reverse=True)
    return {"ok": True, "sessions": sessions}


def clean_message(text: str) -> str:
    """One trailing newline goes (the message is sent with Enter), and so do
    control characters other than newline and tab: an escape sequence could
    end the bracketed paste early."""
    text = text.replace("\r\n", "\n")
    if text.endswith("\n"):
        text = text[:-1]
    return re.sub(r"[\x00-\x08\x0b-\x1f\x7f]", "", text)


def cmd_send(key: str, turn: int, text: str) -> dict:
    if not valid_key(key):
        return {"ok": False, "error": "bad key"}
    text = clean_message(text)
    if not text.strip():
        return {"ok": False, "error": "There is nothing to send."}
    with live_lock():
        found = checked_entry(key)
        if found is None:
            return {"ok": False, "error": "That AI session has ended."}
        entry, _ = found
        if entry.get("state") == "asking":
            return {"ok": False, "error": "The AI is asking something; answer it first."}
        if entry.get("state") != "waiting":
            return {"ok": False, "error": "The AI is still working; wait until it finishes."}
        if entry.get("turn") != turn:
            return {"ok": False, "error": STALE}
        entry.update(state="working", turn=turn + 1, pending=turn + 1, updated=int(time.time()))
        save_entry(entry)
    socket_path, pane = entry["socket"], entry["pane"]
    buffer = f"mx-send-{uuid.uuid4().hex[:8]}"
    try:
        # The text goes through stdin, never an argument or a shell.
        steps = [
            ("load-buffer", "-b", buffer, "-"),
            ("paste-buffer", "-p", "-d", "-b", buffer, "-t", pane),
            ("send-keys", "-t", pane, "Enter"),
        ]
        for step in steps:
            if step[0] == "send-keys":
                time.sleep(SEND_PAUSE)
            proc = tmux(socket_path, *step, data=text.encode() if step[0] == "load-buffer" else None)
            if proc.returncode != 0:
                raise OSError(proc.stderr.decode(errors="replace").strip() or f"tmux {step[0]} failed")
    except (OSError, subprocess.SubprocessError) as e:
        with contextlib.suppress(OSError, subprocess.SubprocessError):
            tmux(socket_path, "delete-buffer", "-b", buffer)
        with live_lock():
            now = load_entry(key)
            if now and now.get("pending") == turn + 1 and now.get("turn") == turn + 1:
                now.update(state="waiting", turn=turn)
                now.pop("pending", None)
                save_entry(now)
        return {"ok": False, "error": f"Could not type into the session: {e}"}
    return {"ok": True, "turn": turn + 1}


def cmd_screen(key: str, lines: int = 60) -> dict:
    if not valid_key(key):
        return {"ok": False, "error": "bad key"}
    with live_lock():
        found = checked_entry(key)
    if found is None:
        return {"ok": False, "error": "That AI session has ended."}
    entry, _ = found
    lines = max(1, min(int(lines), 5000))
    proc = tmux(entry["socket"], "capture-pane", "-p", "-J", "-t", entry["pane"], "-S", f"-{lines}")
    if proc.returncode != 0:
        return {"ok": False, "error": proc.stderr.decode(errors="replace").strip() or "capture failed"}
    data = proc.stdout
    if len(data) > SCREEN_CAP:
        data = data[-SCREEN_CAP:]
    return {"ok": True, "text": data.decode(errors="ignore")}


def cmd_live_register(tool_id: str, socket_name: str, pane: str) -> dict:
    """Called by the shell function right after it starts a tool without a
    hook at its start (Codex), so it is listed before its first turn ends.
    It counts as waiting: when it is in fact busy with a prompt given on its
    command line, a message sent now waits in its queue."""
    if tool_id not in TOOLS or (pane and not re.fullmatch(r"%[0-9]+", pane)):
        return {"ok": False, "error": "bad arguments"}
    entry = live_event(tool_id, "launch", socket_name=socket_name, pane=pane)
    return {"ok": entry is not None, "key": entry["key"] if entry else None}


# The shell side: our tmux config and a block in ~/.bashrc / ~/.zshrc.


def terminfo_has(name: str) -> bool:
    dirs = [os.environ.get("TERMINFO", ""), str(home() / ".terminfo"), "/etc/terminfo", "/lib/terminfo"]
    dirs += ["/usr/share/terminfo", "/usr/lib/terminfo", "/usr/share/lib/terminfo"]
    return any(d and (Path(d) / name[0] / name).exists() for d in dirs)


SAFE_PATH = re.compile(r"[A-Za-z0-9_./+-]+")


def tmux_conf_text() -> str:
    term = "tmux-256color" if terminfo_has("tmux-256color") else "screen-256color"
    lines = [
        "# Written by multiplex-agent: AI tools started from your shell run here, so",
        "# the Multiplex app can show them and send them your next message.",
        "set -g status off",
        "set -g mouse on",
        "set -g history-limit 50000",
        f"set -g default-terminal {term}",
        "set -s escape-time 10",
        "set -s extended-keys on",
    ]
    exit_dir = str(tmux_exit_dir())
    if SAFE_PATH.fullmatch(exit_dir):
        # Keep the tool's exit status for the shell function, then close.
        lines += [
            "set -g remain-on-exit on",
            "set-hook -g pane-died 'run-shell \""
            f"mkdir -p {exit_dir} && echo #{{pane_dead_status}} > {exit_dir}/#{{q:session_name}}"
            "\"; kill-pane'",
        ]
    return "\n".join(lines) + "\n"


SHELL_RUNNER = """\
__multiplex_tmux() {
  local tool="$1" bin="$2" conf=@CONF@ agent=@AGENT@ exitdir=@EXITDIR@ n=1 name pane rc
  shift 2
  if [ -n "${TMUX-}" ] || [ -n "${MULTIPLEX_NO_TMUX-}" ] || ! [ -t 0 ] || ! [ -t 1 ] \\
    || ! command -v tmux >/dev/null 2>&1; then
    command "$bin" "$@"; return
  fi
  case $- in *i*) ;; *) command "$bin" "$@"; return ;; esac
  while tmux -L multiplex -f "$conf" has-session -t "=mx-$tool-$n" 2>/dev/null; do n=$((n + 1)); done
  name="mx-$tool-$n"
  rm -f "$exitdir/$name"
  pane=$(tmux -L multiplex -f "$conf" new-session -d -P -F '#{pane_id}' -s "$name" -c "$PWD" \\
    -x "${COLUMNS:-80}" -y "${LINES:-24}" -- env PATH="$PATH" "$bin" "$@") || { command "$bin" "$@"; return; }
  if [ "$tool" = codex ]; then
    "$agent" live-register codex --socket multiplex --pane "$pane" >/dev/null 2>&1
  fi
  tmux -L multiplex -f "$conf" attach-session -t "=$name"
  if [ -f "$exitdir/$name" ]; then
    rc=$(cat "$exitdir/$name"); rm -f "$exitdir/$name"; return "${rc:-0}"
  fi
  return 0
}
"""


def shell_function(tool: Tool, binary: str) -> str:
    direct = "|".join(tool.direct)
    lines = [f"function {binary} {{", "  local a"]
    if direct:
        lines.append(f'  for a in "$@"; do case $a in {direct}) command {binary} "$@"; return ;; esac; done')
    if tool.subcommands:
        subs = "|".join(tool.subcommands)
        lines.append(f'  case ${{1-}} in {subs}) command {binary} "$@"; return ;; esac')
    lines += [f'  __multiplex_tmux {tool.id} {binary} "$@"', "}"]
    return "\n".join(lines) + "\n"


def rc_block(cfg: dict) -> str:
    """Shell functions that start each enabled, installed tool in tmux."""
    q = shlex.quote
    runner = (
        SHELL_RUNNER.replace("@CONF@", q(str(tmux_conf_path())))
        .replace("@AGENT@", q(str(agent_path())))
        .replace("@EXITDIR@", q(str(tmux_exit_dir())))
    )
    funcs = [
        shell_function(t, b)
        for t in enabled_tools(cfg)
        if t.installed()
        for b in t.binaries
        if re.fullmatch(r"[A-Za-z0-9_-]+", b)
    ]
    return (
        f"{RC_START} added by Multiplex; `multiplex-agent tmux --off` removes it\n"
        "# AI tools start in tmux so the Multiplex app can see them and send them a message.\n"
        "# Set MULTIPLEX_NO_TMUX=1 to start one directly.\n" + runner + "".join(funcs) + RC_END + "\n"
    )


def set_rc_block(path: Path, block: str | None) -> bool:
    """Puts `block` in the file in place of ours (None removes it). Nothing
    outside the block is touched. Returns whether the file changed."""
    target = path.resolve()  # a dotfiles symlink stays a symlink
    text = file_text(target)
    m = RC_RE.search(text)
    if block is None:
        new = text[: m.start()] + text[m.end() :] if m else text
    elif m:
        new = text[: m.start()] + block + text[m.end() :]
    else:
        new = text + ("" if not text or text.endswith("\n") else "\n") + block
    if new == text:
        return False
    write_atomic(target, new, mode=target.stat().st_mode & 0o777)
    return True


def set_rc_blocks(cfg: dict | None) -> list[str]:
    """Our block in the shell startup files that exist (removed with None).
    Returns the files that hold it."""
    block = rc_block(cfg) if cfg is not None else None
    holding = []
    for name in RC_FILES:
        path = home() / name
        if path.is_file():
            set_rc_block(path, block)
            if block is not None:
                holding.append(str(path))
    return holding


def apply_tmux(cfg: dict) -> dict:
    if cfg.get("tmux"):
        write_if_changed(tmux_conf_text().encode(), tmux_conf_path())
        files = set_rc_blocks(cfg)
    else:
        files = set_rc_blocks(None)
    return {"ok": True, "tmux": bool(cfg.get("tmux")), "tmux_missing": not shutil.which("tmux"), "rc_files": files}


def cmd_tmux(cfg: dict, on: bool | None) -> dict:
    if on is not None:
        cfg["tmux"] = on
        save_config(cfg)
        return apply_tmux(cfg)
    present = [str(home() / n) for n in RC_FILES if RC_START in file_text(home() / n)]
    return {"ok": True, "tmux": bool(cfg.get("tmux")), "tmux_missing": not shutil.which("tmux"), "rc_files": present}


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
    if cfg.get("tmux"):
        with contextlib.suppress(OSError):
            res["tmux"] = apply_tmux(cfg)
    link = home() / ".local" / "bin" / "multiplex-agent"
    with contextlib.suppress(OSError):
        link.parent.mkdir(parents=True, exist_ok=True)
        if link.is_symlink() or not link.exists():
            if link.is_symlink():
                link.unlink()
            link.symlink_to(agent_path())
    res["root_pam"] = pam_installed()
    if cfg.get("sync") and cfg.get("remote") and not args.no_sync:
        res["sync"] = do_sync(cfg)
        res["ok"] = res["sync"].get("ok", False)
        if not res["ok"]:
            res["error"] = res["sync"].get("error")
    return res


def public_config(cfg: dict) -> dict:
    return {k: cfg.get(k) for k in ("machine", "remote", "sync", "sessions", "days", "relay", "root", "tmux")} | {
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
        if cfg.get("tmux"):
            with contextlib.suppress(OSError):
                apply_tmux(cfg)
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
        "root_pam": pam_installed(),
        "last_sync": status.get("last_sync") or None,
        "last_sync_error": status.get("last_error") or None,
        "last_error": status.get("last_error", ""),
        "pending": len([i for i in inbox_items() if i.get("kind") != "notice"]) if inbox_dir().is_dir() else 0,
    }


def cmd_hub_init(path: str, pubkey: str) -> dict:
    """Run on the VPS that hosts the hub: a bare repository, and the sync key
    allowed in with git-shell only (no terminal, no forwarding)."""
    repo = Path(local_path(path))
    if not (repo / "HEAD").exists():
        repo.mkdir(parents=True, exist_ok=True)
        proc = subprocess.run(["git", "init", "-q", "--bare", "-b", HUB_BRANCH, str(repo)], capture_output=True, text=True)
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
    h.add_argument("event", choices=("session-start", "prompt", "stop", "ask", "permission", "answered", "notify"))
    a = sub.add_parser("askpass")
    a.add_argument("prompt", nargs="?", default="Password:")
    a.add_argument("--ready", action="store_true", help="exit 0 if the phone can approve sudo now")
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
    sm = sub.add_parser("shared")
    sm.add_argument("action", choices=("get", "set"))
    sub.add_parser("live")
    sd = sub.add_parser("send")
    sd.add_argument("key")
    sd.add_argument("--turn", type=int, required=True)
    sc = sub.add_parser("screen")
    sc.add_argument("key")
    sc.add_argument("--lines", type=int, default=60)
    tm = sub.add_parser("tmux")
    tmg = tm.add_mutually_exclusive_group()
    tmg.add_argument("--on", dest="on", action="store_true", default=None)
    tmg.add_argument("--off", dest="on", action="store_false")
    lr = sub.add_parser("live-register")
    lr.add_argument("tool")
    lr.add_argument("--socket", default="")
    lr.add_argument("--pane", default="")
    rp = sub.add_parser("root-pam", help="sudo skips the fingerprint reader while the phone can approve")
    rp.add_argument("action", choices=("enable", "install", "uninstall", "status"))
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
    elif args.cmd == "root-pam":
        if args.action in ("install", "uninstall") and os.geteuid() != 0 and not os.environ.get("MULTIPLEX_PAM_FILE"):
            out({"ok": False, "error": "run it with sudo"})
            return 1
        res = {"enable": pam_enable, "install": pam_install, "uninstall": pam_uninstall}.get(
            args.action, lambda: {"ok": True, "root_pam": pam_installed()}
        )()
        out(res)
        return 0 if res.get("ok") else 1
    elif args.cmd == "askpass":
        return cmd_askpass(cfg, args.prompt, ready=args.ready)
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
    elif args.cmd == "shared":
        try:
            text = read_stdin_text(SHARED_CAP) if args.action == "set" else None
            res = cmd_shared_get(cfg) if text is None else cmd_shared_set(cfg, text)
        except (SyncError, subprocess.TimeoutExpired, OSError, ValueError) as e:
            res = {"ok": False, "error": str(e)}
        out(res)
        return 0 if res.get("ok") else 1
    elif args.cmd in ("live", "send", "screen", "tmux", "live-register"):
        try:
            if args.cmd == "live":
                res = cmd_live()
            elif args.cmd == "send":
                res = cmd_send(args.key, args.turn, read_stdin_text(SEND_CAP))
            elif args.cmd == "screen":
                res = cmd_screen(args.key, args.lines)
            elif args.cmd == "tmux":
                res = cmd_tmux(cfg, args.on)
            else:
                res = cmd_live_register(args.tool, args.socket, args.pane)
        except (OSError, subprocess.SubprocessError, ValueError) as e:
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
