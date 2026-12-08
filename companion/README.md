# Omarchy companion

`agent/multiplex_agent.py` is the small program Multiplex installs on each
computer you add (Python 3 standard library only). The app talks to it over
the SSH connection it already has.

| Job | How |
|---|---|
| Memory sync | Each enabled AI tool's memory (see the table below) and, if wanted, session transcripts live in a private git hub (a GitHub repository or a bare repository on your VPS), each tool in its own folder (`claude/`, `codex/`, ...). Claude Code hooks pull when a session starts and push when Claude stops; Codex's `notify` pushes when a Codex turn ends. Home folders are stored as `~`, so the same project on two machines shares one memory. Credentials, tokens, settings, databases and logs never leave the machine. |
| Tools | `tools` lists the known tools (`installed`, `enabled`, and whether memory, sessions and relay are supported); `tools --enable ID` / `--disable ID` choose. Without a choice: Claude Code plus every other tool that is on `PATH` and has its folder here. A disabled tool's files stay in the hub for the machines that use it. |
| Shared memory | `shared/MEMORY.md` in the hub is written into every enabled tool's global instruction file between `<!-- multiplex:shared:start -->` and `<!-- multiplex:shared:end -->`. Start it by putting the two markers with text in any of those files; edit it in any of them (when several were edited, the most recently changed file wins); empty it to end it. Nothing outside the markers is touched, the block is not part of the tool's own copy in the hub, and turning a tool off removes its block. |
| Memory history | Every sync is a commit in the hub. Paths are the enabled tools' folders, `shared/` and `sessions/`. `history [--limit N] [--path P]` lists versions (machine, time, files changed), `show <rev> <path>` gives a file as it was plus its diff, and `restore <rev> [--path P]` brings back one file or the whole memory as a new commit that syncs to every machine (history is never rewritten; refused while sync is off). |
| Questions and permissions | Claude Code's `PreToolUse` (AskUserQuestion) and `PermissionRequest` hooks put the request in `~/.local/state/multiplex/inbox`. While the phone watches (`inbox wait`), it answers; otherwise Claude asks in the terminal as usual. Codex gets a `notify` line in `~/.codex/config.toml` (never replacing one of yours) that tells the phone "Codex finished". |
| Root | With root on, Claude's shell runs `sudo -A`, and the askpass helper asks the phone, which fills in the root password after a fingerprint. |
| Continue work | `sessions list` shows every machine's sessions from the hub, each with its `tool`; `sessions prepare <id>` pulls one and gives the tool's command, `claude --resume <id>` or `codex resume <id>` (cloning the project when the folder is missing). |
| Omarchy | `desktop info/themes/theme-set/lock/clipboard-get/clipboard-set/screenshot/volume/mute/play-pause/next/previous/notify/open/agent`. |

### Tools

| Tool | Folder | Synced (hub `<id>/`) | Never synced | Sessions | Relay |
|---|---|---|---|---|---|
| Claude Code (`claude`) | `~/.claude` (`CLAUDE_CONFIG_DIR`) | `CLAUDE.md`, `keybindings.json`, skills, commands, agents, rules, output-styles, agent-memory, workflows, themes, `projects/*/memory` | `.credentials.json`, `settings*.json` | `projects/*/*.jsonl`, `claude --resume` | hooks: questions, permissions, sudo, notices |
| Codex (`codex`) | `~/.codex` (`CODEX_HOME`) | `AGENTS.md`, `skills` (not `.system`) | `auth.json`, `config.toml`, `history.jsonl`, `installation_id`, `*.sqlite*` | `sessions/YYYY/MM/DD/rollout-*-<id>.jsonl`, `codex resume` | `notify`: "Codex finished" |
| Gemini CLI (`gemini`) | `~/.gemini` | `GEMINI.md` | `oauth_creds.json`, `google_accounts.json`, `settings.json`, `tmp` | no | no |
| opencode (`opencode`) | `~/.config/opencode` | `AGENTS.md` | `opencode.json`, `cli.json` | no | no |
| Qwen Code (`qwen`) | `~/.qwen` | `QWEN.md` | `oauth_creds.json`, `settings.json`, `tmp` | no | no |

Everywhere: `.git`, `.env`, `*.sqlite*`, `*.db`, `*.log`, `auth.json`, `.credentials.json`, `oauth_creds.json` are never synced. A new tool is one row of `TOOLS` in the agent.

Test: `python3 -m unittest discover -s companion/agent`

## How it is checked

| What | Where |
|---|---|
| Agent: sync, merges, deletions, tools (detection, on/off, old configs), each tool's memory and secrets, shared memory, memory history and restore, relay, Codex notify, sudo, sessions of Claude and Codex, hub key | `python3 -m unittest discover -s companion/agent` |
| App side: settings, client, service, screens | `flutter test test/companion_test.dart test/companion_ui_test.dart` |
| The app's commands against the real agent in a shell | `flutter test test/companion_e2e_test.dart` |
| Three computers (VPS hub, laptop, desktop) as separate sshd instances: git-only key, memory both ways, resuming a session elsewhere, sync off | `flutter test test/companion_machines_test.dart` (needs `/usr/bin/sshd`) |
| The phone's side without a phone: the app's inbox over real SSH to the real agent; root approved and denied by (simulated) fingerprint, a question answered, and with `MULTIPLEX_REAL_CLAUDE=1` a real Claude Code run that waits for the phone to allow a command | `flutter test test/companion_phone_test.dart` |
| Screens for the design file, drawn by the real widgets | `flutter test tool/design_shots/companion_shots_test.dart --dart-define=SHOTS_DIR=<folder>` |
