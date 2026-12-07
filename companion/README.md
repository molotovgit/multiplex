# Omarchy companion

`agent/multiplex_agent.py` is the small program Multiplex installs on each
computer you add (Python 3 standard library only). The app talks to it over
the SSH connection it already has.

| Job | How |
|---|---|
| Memory sync | Claude's memory (`CLAUDE.md`, auto memory, skills, commands, agents, rules, output styles) and, if wanted, session transcripts live in a private git hub: a GitHub repository or a bare repository on your VPS. Claude Code hooks pull when a session starts and push when Claude stops. Home folders are stored as `~`, so the same project on two machines shares one memory. Credentials, `settings.json` and caches never leave the machine. |
| Questions and permissions | `PreToolUse` (AskUserQuestion) and `PermissionRequest` hooks put the request in `~/.local/state/multiplex/inbox`. While the phone watches (`inbox wait`), it answers; otherwise Claude asks in the terminal as usual. |
| Root | With root on, Claude's shell runs `sudo -A`, and the askpass helper asks the phone, which fills in the root password after a fingerprint. |
| Continue work | `sessions list` shows every machine's sessions from the hub; `sessions prepare <id>` pulls one and gives the `claude --resume` command (cloning the project when the folder is missing). |
| Omarchy | `desktop info/themes/theme-set/lock/clipboard-get/clipboard-set/screenshot/volume/mute/play-pause/next/previous/notify/open/agent`. |

Test: `python3 -m unittest discover -s companion/agent`
