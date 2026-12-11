/// What the agent reports about the AI tools on a computer and the AI
/// sessions running there that the phone can follow and message.
library;

/// One AI tool the companion knows (Claude Code, Codex, ...).
class AiTool {
  const AiTool({
    required this.id,
    required this.label,
    required this.installed,
    required this.enabled,
    this.memory = false,
    this.sessions = false,
    this.relay = false,
  });

  final String id;
  final String label;

  /// Found on the computer.
  final bool installed;

  /// The companion looks after it there: sessions, hooks, tmux.
  final bool enabled;

  /// Hindsight is wired into it there: it shares the AI memory.
  final bool memory;

  /// Its sessions can be continued on another computer.
  final bool sessions;

  /// Its questions come to the phone.
  final bool relay;

  /// Worth a switch: there, or still turned on.
  bool get shown => installed || enabled;

  factory AiTool.fromJson(Map<String, dynamic> j) {
    final id = j['id'] as String? ?? '';
    return AiTool(
      id: id,
      label: (j['label'] as String?)?.trim().isNotEmpty == true ? j['label'] as String : id,
      installed: j['installed'] == true,
      enabled: j['enabled'] == true,
      memory: j['memory'] == true,
      sessions: j['sessions'] == true,
      relay: j['relay'] == true,
    );
  }

  static List<AiTool> listFrom(Map<String, dynamic> json) => [
    for (final t in (json['tools'] as List? ?? const []))
      if (t is Map) AiTool.fromJson(t.cast<String, dynamic>()),
  ];
}

/// Whether AI tools start inside tmux on a computer, so the phone can
/// message them.
class TmuxState {
  const TmuxState({required this.on, required this.missing, this.rcFiles = const []});

  final bool on;

  /// tmux is not installed there.
  final bool missing;

  /// The shell start-up files that start the tools inside tmux.
  final List<String> rcFiles;

  factory TmuxState.fromJson(Map<String, dynamic> j) => TmuxState(
    on: j['tmux'] == true,
    missing: j['tmux_missing'] == true,
    rcFiles: [for (final f in (j['rc_files'] as List? ?? const [])) '$f'],
  );
}

/// What a running AI is doing.
enum RunningState {
  /// Busy with the last message.
  working('Working'),

  /// Done, and ready for a message.
  waiting('Waiting for you'),

  /// Stopped on a question or permission; answer it in the inbox.
  asking('Asking');

  const RunningState(this.label);

  final String label;

  static RunningState parse(Object? value) => values.where((s) => s.name == value).firstOrNull ?? RunningState.working;
}

/// An AI session running in tmux on a computer.
class RunningAi {
  const RunningAi({
    required this.key,
    required this.tool,
    required this.sessionId,
    required this.cwd,
    required this.state,
    required this.turn,
    this.updated,
    this.lastReply = '',
    this.attach = '',
    this.title = '',
  });

  /// How the agent names it in `send` and `screen`.
  final String key;
  final String tool;
  final String sessionId;

  /// Its folder, with the home folder written "~".
  final String cwd;
  final RunningState state;

  /// Counts the messages it has finished; `send` needs the one the user saw.
  final int turn;
  final DateTime? updated;
  final String lastReply;

  /// The command that shows it in a terminal on the computer.
  final String attach;

  /// Its session's name (summary or first prompt), as Continue work shows
  /// it; empty until it has one.
  final String title;

  RunningAi withState(RunningState state, int turn) => RunningAi(
    key: key,
    tool: tool,
    sessionId: sessionId,
    cwd: cwd,
    state: state,
    turn: turn,
    updated: updated,
    lastReply: lastReply,
    attach: attach,
    title: title,
  );

  factory RunningAi.fromJson(Map<String, dynamic> j) {
    final updated = j['updated'];
    return RunningAi(
      key: j['key'] as String? ?? '',
      tool: j['tool'] as String? ?? '',
      sessionId: j['session_id'] as String? ?? '',
      cwd: j['cwd'] as String? ?? '',
      state: RunningState.parse(j['state']),
      turn: (j['turn'] as num?)?.toInt() ?? 0,
      updated: updated is num && updated > 0 ? DateTime.fromMillisecondsSinceEpoch(updated.toInt() * 1000) : null,
      lastReply: j['last_reply'] as String? ?? '',
      attach: j['attach'] as String? ?? '',
      title: j['title'] is String ? (j['title'] as String).trim() : '',
    );
  }
}
