/// One choice Claude offers in a question.
class QuestionOption {
  const QuestionOption(this.label, this.description);

  final String label;
  final String description;
}

/// One of the questions in Claude's AskUserQuestion.
class ClaudeQuestion {
  const ClaudeQuestion({
    required this.question,
    required this.header,
    required this.options,
    required this.multiSelect,
  });

  final String question;
  final String header;
  final List<QuestionOption> options;
  final bool multiSelect;

  factory ClaudeQuestion.fromJson(Map<String, dynamic> j) => ClaudeQuestion(
    question: j['question'] as String? ?? '',
    header: j['header'] as String? ?? '',
    multiSelect: j['multiSelect'] == true,
    options: [
      for (final o in (j['options'] as List? ?? const []))
        if (o is Map) QuestionOption(o['label'] as String? ?? '', o['description'] as String? ?? ''),
    ],
  );
}

/// What a request from a computer wants.
enum RequestKind { question, permission, sudo }

/// Something Claude, or sudo, is waiting on the phone for.
class CompanionRequest {
  const CompanionRequest({
    required this.id,
    required this.kind,
    required this.machine,
    required this.created,
    this.hostId = '',
    this.cwd = '',
    this.questions = const [],
    this.tool = '',
    this.detail = '',
    this.description = '',
  });

  final String id;
  final RequestKind kind;

  /// The computer's name, as the agent knows it.
  final String machine;

  /// The saved host it came from; set by the app, not the computer.
  final String hostId;
  final DateTime created;
  final String cwd;

  /// For [RequestKind.question].
  final List<ClaudeQuestion> questions;

  /// For [RequestKind.permission]: the tool, and what it would do. For
  /// [RequestKind.sudo]: the command run as root.
  final String tool;
  final String detail;
  final String description;

  /// The same request, marked as coming from the saved host [id].
  CompanionRequest withHost(String id) => CompanionRequest(
    id: this.id,
    kind: kind,
    machine: machine,
    hostId: id,
    created: created,
    cwd: cwd,
    questions: questions,
    tool: tool,
    detail: detail,
    description: description,
  );

  /// The title on the phone.
  String get title => switch (kind) {
    RequestKind.question =>
      questions.length == 1 ? questions.first.question : 'The AI has ${questions.length} questions',
    RequestKind.permission => 'Allow $tool?',
    RequestKind.sudo => 'Run as root?',
  };

  static CompanionRequest? fromJson(Map<String, dynamic> j) {
    final kind = switch (j['kind']) {
      'question' => RequestKind.question,
      'permission' => RequestKind.permission,
      'sudo' => RequestKind.sudo,
      _ => null,
    };
    final id = j['id'];
    if (kind == null || id is! String || id.isEmpty) return null;
    final created = j['created'];
    return CompanionRequest(
      id: id,
      kind: kind,
      machine: j['machine'] as String? ?? '',
      created: created is num ? DateTime.fromMillisecondsSinceEpoch(created.toInt() * 1000) : DateTime.now(),
      cwd: j['cwd'] as String? ?? '',
      questions: [
        for (final q in (j['questions'] as List? ?? const []))
          if (q is Map) ClaudeQuestion.fromJson(q.cast<String, dynamic>()),
      ],
      tool: j['tool'] as String? ?? '',
      detail: (kind == RequestKind.sudo ? j['command'] : j['detail']) as String? ?? '',
      description: j['description'] as String? ?? '',
    );
  }

  /// The answer to a question: each question's text to the chosen labels
  /// or typed text.
  static Map<String, dynamic> answers(Map<String, String> byQuestion) => {'answers': byQuestion};

  static Map<String, dynamic> allow() => {'behavior': 'allow'};

  static Map<String, dynamic> deny([String message = '']) => {
    'behavior': 'deny',
    if (message.trim().isNotEmpty) 'message': message.trim(),
  };

  /// Hands the question back to the terminal.
  static Map<String, dynamic> skip() => {'skip': true};

  static Map<String, dynamic> password(String password) => {'password': password};
}

/// [text] without its Markdown marks, for a notification, which shows
/// them literally: `**bold**`, `` `code` ``, `[link](url)` and headings
/// become plain words, list bullets "•". Its lines stay as they were.
String plainText(String text) => text
    .replaceAll('\r\n', '\n')
    .replaceAllMapped(RegExp(r'\[([^\]]*)\]\([^)]*\)'), (m) => m[1]!)
    .replaceAll(RegExp(r'\*\*|__|`'), '')
    .replaceAll(RegExp(r'^[ \t]*#{1,6}[ \t]+', multiLine: true), '')
    .replaceAllMapped(RegExp(r'^([ \t]*)[-*+][ \t]+', multiLine: true), (m) => '${m[1]}• ')
    .replaceAll(RegExp(r'\n{3,}'), '\n\n')
    .trim();

/// A heads-up from a computer, such as "Claude finished".
class CompanionNotice {
  const CompanionNotice({
    required this.title,
    required this.body,
    required this.machine,
    this.hostId = '',
    this.type = '',
    this.sessionId = '',
    this.cwd = '',
    this.agent = '',
  });

  factory CompanionNotice.fromJson(Map<String, dynamic> j) {
    String field(String key) => j[key] is String ? j[key] as String : '';
    return CompanionNotice(
      title: field('title'),
      body: field('body'),
      machine: field('machine'),
      type: field('type'),
      sessionId: field('session_id'),
      cwd: field('cwd'),
      agent: field('agent'),
    );
  }

  final String title;
  final String body;
  final String machine;

  /// The paired computer it came from (set on the phone).
  final String hostId;

  /// `finished` when an AI ended its turn, `question` or `permission` when
  /// it waits on a choice in its terminal; Claude's own notification types
  /// (`idle_prompt`, `permission_prompt`) otherwise.
  final String type;
  final String sessionId;

  /// Where the AI works, as the computer writes it (`~/Work/app`).
  final String cwd;

  /// The AI's tool id (`claude`, `codex`).
  final String agent;

  /// About one AI session (it finished, or waits on a choice), and the
  /// phone can open that AI's terminal.
  bool get opensAi => const {'finished', 'question', 'permission'}.contains(type) && sessionId.isNotEmpty;

  /// The AI waits on a choice in its terminal.
  bool get asks => opensAi && type != 'finished';

  CompanionNotice withHost(String id) => CompanionNotice(
    title: title,
    body: body,
    machine: machine,
    hostId: id,
    type: type,
    sessionId: sessionId,
    cwd: cwd,
    agent: agent,
  );
}

/// One answer of `inbox wait`.
class InboxBatch {
  const InboxBatch(this.requests, this.notices);

  final List<CompanionRequest> requests;
  final List<CompanionNotice> notices;

  factory InboxBatch.fromJson(Map<String, dynamic> j) => InboxBatch(
    [
      for (final r in (j['requests'] as List? ?? const []))
        if (r is Map) ?CompanionRequest.fromJson(r.cast<String, dynamic>()),
    ],
    [
      for (final n in (j['notices'] as List? ?? const []))
        if (n is Map) CompanionNotice.fromJson(n.cast<String, dynamic>()),
    ],
  );
}
