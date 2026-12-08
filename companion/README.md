# Omarchy companion

`agent/multiplex_agent.py` is the small program Multiplex installs on each
computer you add (Python 3 standard library only). The app talks to it over
the SSH connection it already has.

| Job | How |
|---|---|
| Memory sync | Each enabled AI tool's memory (see the table below) and, if wanted, session transcripts live in a private git hub (a GitHub repository or a bare repository on your VPS), each tool in its own folder (`claude/`, `codex/`, ...). Claude Code hooks pull when a session starts and push when Claude stops; Codex's `notify` pushes when a Codex turn ends. Home folders are stored as `~`, so the same project on two machines shares one memory. Credentials, tokens, settings, databases and logs never leave the machine. |
| Tools | `tools` lists the known tools (`installed`, `enabled`, and whether memory, sessions and relay are supported); `tools --enable ID` / `--disable ID` choose. Without a choice: Claude Code plus every other tool that is on `PATH` and has its folder here. A disabled tool's files stay in the hub for the machines that use it. |
| Shared memory | `shared/MEMORY.md` in the hub is written into every enabled tool's global instruction file between `<!-- multiplex:shared:start -->` and `<!-- multiplex:shared:end -->`. Start it by putting the two markers with text in any of those files; edit it in any of them (when several were edited, the most recently changed file wins); empty it to end it. Nothing outside the markers is touched, the block is not part of the tool's own copy in the hub, and turning a tool off removes its block. |
| Shared memory from the phone | `shared get` gives `{"ok":true,"text":"..."}` (the hub's `shared/MEMORY.md`, `""` when there is none). `shared set` takes the new text on stdin (UTF-8, at most 256 KB; empty ends shared memory), commits it as "Shared memory from <machine>", pushes it and writes it into every enabled tool's instruction file, then answers `{"ok":true,"rev":"<sha>"}`. Refused while sync is off. |
| Sync from inside the AI | Setup puts `~/.claude/commands/sync-memory.md` in place for Claude Code, so `/sync-memory` runs `multiplex-agent sync` (allowed without a prompt) and reports the result in one line. The file carries a `multiplex-agent command` tag: a file of yours with that name is never replaced or removed. It is not synced through the hub (it names this machine's agent by its full path, and removing it on one machine must not delete it everywhere); each machine's setup writes its own, uninstall removes it. Codex gets none: Codex 0.174 has no `~/.codex/prompts` custom prompts any more. |
| Memory history | Every sync is a commit in the hub. Paths are the enabled tools' folders, `shared/` and `sessions/`. `history [--limit N] [--path P]` lists versions (machine, time, files changed), `show <rev> <path>` gives a file as it was plus its diff, and `restore <rev> [--path P]` brings back one file or the whole memory as a new commit that syncs to every machine (history is never rewritten; refused while sync is off). |
| Questions and permissions | Claude Code's `PreToolUse` (AskUserQuestion) and `PermissionRequest` hooks put the request in `~/.local/state/multiplex/inbox`. While the phone watches (`inbox wait`), it answers; otherwise Claude asks in the terminal as usual. Codex gets a `notify` line in `~/.codex/config.toml` (never replacing one of yours) that tells the phone "Codex finished". |
| Root | With root on, Claude's shell runs `sudo -A`, and the askpass helper asks the phone, which fills in the root password after a fingerprint. |
| Continue work | `sessions list` shows every machine's sessions from the hub, each with its `tool`; `sessions prepare <id>` pulls one and gives the tool's command, `claude --resume <id>` or `codex resume <id>` (cloning the project when the folder is missing). |
| Message a running AI (tmux) | Opt-in: `tmux --on` / `--off` (answers `{"ok":true,"tmux":true,"tmux_missing":false,"rc_files":[...]}`; plain `tmux` reports). On, a tagged block in `~/.bashrc` and `~/.zshrc` (only those that exist; nothing outside the block is touched; removed by `--off` and `uninstall`) defines a shell function for each enabled, installed tool: in an interactive terminal outside tmux, `claude ...` starts the real `claude` with its arguments in its own session `mx-claude-<n>` on a dedicated server (`tmux -L multiplex`, config `~/.local/share/multiplex/tmux.conf`: no status bar, mouse on, long history) in the current folder, attaches, and returns the tool's exit status. Inside tmux, in a script, with `MULTIPLEX_NO_TMUX=1`, without tmux, or for one-shot uses (`-p`, `--help`, `--version`, `codex exec`, ...) the real binary runs directly. |
| Live registry | `~/.local/state/multiplex/live/<key>.json`, one per tmux pane (ours or your own tmux): tool, session id, folder, socket, pane, the tool's pid, `state` (`working` / `waiting` / `asking`), `turn`, `last_reply` (2000 chars). Claude Code's hooks keep it (SessionStart, UserPromptSubmit: working and turn + 1, Stop: waiting with the reply, AskUserQuestion / permission / notification: asking); Codex is registered by the shell function and its `notify` ends each turn. Kept only with tmux on. An entry whose pane is gone, or whose tool is no longer the pane's foreground process, is dropped when read. |
| `live`, `send`, `screen` | `live` → `{"ok":true,"sessions":[{key, tool, session_id, cwd, state, turn, updated, last_reply, attach}]}` (`attach` is e.g. `tmux -L multiplex attach -t mx-claude-1`). `send <key> --turn N` takes the message on stdin (UTF-8, 32 KB; one trailing newline and control characters other than newline and tab are dropped) and types it only when the AI is `waiting` and still on turn `N` (else `{"ok":false,"error":"The AI has moved on since you looked; check it again."}` and similar), as a bracketed paste (`tmux load-buffer` from stdin, `paste-buffer -p`) followed by Enter; it answers `{"ok":true,"turn":N+1}`. The text never passes through a shell or an argument. `screen <key> [--lines 60]` → `{"ok":true,"text":...}` (the pane with that much history, 64 KB at most), for the phone's read-only view. From another computer: `ssh host multiplex-agent send <key> --turn N <<< "text"`. |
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
| Agent: sync, merges, deletions, tools (detection, on/off, old configs), each tool's memory and secrets, shared memory (also `shared get/set`), memory history and restore, relay, Codex notify, sudo, sessions of Claude and Codex, hub key, `/sync-memory` file, status `last_sync`; tmux: the shell block and functions (a real interactive bash starting a tool in tmux), and `live` / `send` / `screen` against a real tmux server on a private socket with fake AI tools in panes (skipped without tmux) | `python3 -m unittest discover -s companion/agent` |
| App side: settings, client, service, screens | `flutter test test/companion_test.dart test/companion_ui_test.dart` |
| The app's commands against the real agent in a shell | `flutter test test/companion_e2e_test.dart` |
| Three computers (VPS hub, laptop, desktop) as separate sshd instances: git-only key, memory both ways, resuming a session elsewhere, sync off | `flutter test test/companion_machines_test.dart` (needs `/usr/bin/sshd`) |
| The phone's side without a phone: the app's inbox over real SSH to the real agent; root approved and denied by (simulated) fingerprint, a question answered, and with `MULTIPLEX_REAL_CLAUDE=1` a real Claude Code run that waits for the phone to allow a command | `flutter test test/companion_phone_test.dart` |
| Screens for the design file, drawn by the real widgets | `flutter test tool/design_shots/companion_shots_test.dart --dart-define=SHOTS_DIR=<folder>` |
