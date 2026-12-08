# Omarchy companion

`agent/multiplex_agent.py` is the small program Multiplex installs on each
computer you add (Python 3 standard library only). The app talks to it over
the SSH connection it already has.

| Job | How |
|---|---|
| Memory sync | Claude's memory (`CLAUDE.md`, auto memory, skills, commands, agents, rules, output styles) and, if wanted, session transcripts live in a private git hub: a GitHub repository or a bare repository on your VPS. Claude Code hooks pull when a session starts and push when Claude stops. Home folders are stored as `~`, so the same project on two machines shares one memory. Credentials, `settings.json` and caches never leave the machine. |
| Memory history | Every sync is a commit in the hub. `history [--limit N] [--path P]` lists versions (machine, time, files changed), `show <rev> <path>` gives a file as it was plus its diff, and `restore <rev> [--path P]` brings back one file or the whole memory as a new commit that syncs to every machine (history is never rewritten; refused while sync is off). |
| Questions and permissions | `PreToolUse` (AskUserQuestion) and `PermissionRequest` hooks put the request in `~/.local/state/multiplex/inbox`. While the phone watches (`inbox wait`), it answers; otherwise Claude asks in the terminal as usual. |
| Root | With root on, Claude's shell runs `sudo -A`, and the askpass helper asks the phone, which fills in the root password after a fingerprint. |
| Continue work | `sessions list` shows every machine's sessions from the hub; `sessions prepare <id>` pulls one and gives the `claude --resume` command (cloning the project when the folder is missing). |
| Omarchy | `desktop info/themes/theme-set/lock/clipboard-get/clipboard-set/screenshot/volume/mute/play-pause/next/previous/notify/open/agent`. |

Test: `python3 -m unittest discover -s companion/agent`

## How it is checked

| What | Where |
|---|---|
| Agent: sync, merges, deletions, memory history and restore, relay, sudo, sessions, hub key | `python3 -m unittest discover -s companion/agent` |
| App side: settings, client, service, screens | `flutter test test/companion_test.dart test/companion_ui_test.dart` |
| The app's commands against the real agent in a shell | `flutter test test/companion_e2e_test.dart` |
| Three computers (VPS hub, laptop, desktop) as separate sshd instances: git-only key, memory both ways, resuming a session elsewhere, sync off | `flutter test test/companion_machines_test.dart` (needs `/usr/bin/sshd`) |
| The phone's side without a phone: the app's inbox over real SSH to the real agent; root approved and denied by (simulated) fingerprint, a question answered, and with `MULTIPLEX_REAL_CLAUDE=1` a real Claude Code run that waits for the phone to allow a command | `flutter test test/companion_phone_test.dart` |
| Screens for the design file, drawn by the real widgets | `flutter test tool/design_shots/companion_shots_test.dart --dart-define=SHOTS_DIR=<folder>` |
