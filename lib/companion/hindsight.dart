import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// A reply from the Hindsight server: the HTTP status (0 when it could not
/// be reached) and the body, parsed as JSON.
typedef HindsightReply = ({int status, Object? json});

/// Sends one request to the server. [body] goes as JSON.
typedef HindsightSend = Future<HindsightReply> Function(
  String method,
  Uri uri, {
  String? token,
  Map<String, dynamic>? body,
});

/// Something the user can act on, shown as it is.
class HindsightException implements Exception {
  const HindsightException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// One memory in the bank.
class HindsightMemory {
  const HindsightMemory({
    required this.id,
    required this.text,
    this.context = '',
    this.type = '',
    this.date,
    this.tags = const [],
    this.documentId = '',
  });

  final String id;
  final String text;

  /// Where it came from, in the words of whatever kept it.
  final String context;

  /// "world", "experience", "observation", ...
  final String type;
  final DateTime? date;
  final List<String> tags;
  final String documentId;

  factory HindsightMemory.fromJson(Map<String, dynamic> j) => HindsightMemory(
    id: '${j['id'] ?? ''}',
    text: j['text'] as String? ?? '',
    context: j['context'] as String? ?? '',
    type: (j['fact_type'] ?? j['type']) as String? ?? '',
    date: _date(j['mentioned_at'] ?? j['date'] ?? j['occurred_start']),
    tags: [for (final t in (j['tags'] as List? ?? const [])) '$t'],
    documentId: j['document_id'] as String? ?? '',
  );
}

/// Work the server does in the background, such as taking in a memory.
class HindsightOperation {
  const HindsightOperation({
    required this.id,
    required this.type,
    required this.status,
    this.created,
    this.documentId = '',
    this.items = 0,
    this.error = '',
    this.stage = '',
  });

  final String id;

  /// "retain", "consolidation", ...
  final String type;

  /// "pending", "processing", "completed", "failed", "cancelled".
  final String status;
  final DateTime? created;
  final String documentId;
  final int items;
  final String error;

  /// What it is doing right now, while it runs.
  final String stage;

  bool get waiting => status == 'pending' || status == 'processing';

  factory HindsightOperation.fromJson(Map<String, dynamic> j) {
    final progress = j['progress'];
    return HindsightOperation(
      id: '${j['id'] ?? j['operation_id'] ?? ''}',
      type: (j['operation_type'] ?? j['task_type']) as String? ?? '',
      status: j['status'] as String? ?? '',
      created: _date(j['created_at']),
      documentId: j['document_id'] as String? ?? '',
      items: (j['items_count'] as num?)?.toInt() ?? 0,
      error: j['error_message'] as String? ?? '',
      stage: progress is Map ? '${progress['stage'] ?? ''}' : '',
    );
  }
}

/// What a connection test found.
class HindsightCheck {
  const HindsightCheck({required this.bankExists, required this.banks});

  /// The bank is on the server already. A new one is made by the first
  /// memory kept in it.
  final bool bankExists;

  /// How many banks the server has.
  final int banks;
}

DateTime? _date(Object? v) => v is String ? DateTime.tryParse(v)?.toLocal() : null;

/// The phone's own line to the Hindsight server (over Tailscale): search,
/// browse and add memories, and see what is still being taken in.
class HindsightClient {
  HindsightClient({required String url, required this.apiKey, required this.bank, HindsightSend? send})
    : url = url.replaceFirst(RegExp(r'/+$'), ''),
      _send = send ?? _https;

  final String url;
  final String apiKey;
  final String bank;
  final HindsightSend _send;

  /// Requests that take longer than this fail.
  static const timeout = Duration(seconds: 20);

  Uri _uri(String path, [Map<String, String>? query]) {
    final base = Uri.parse(url);
    return base.replace(path: '${base.path}$path', queryParameters: query);
  }

  String get _bankPath => '/v1/default/banks/${Uri.encodeComponent(bank)}';

  Future<Map<String, dynamic>> _call(String method, String path, {Map<String, String>? query, Map<String, dynamic>? body}) async {
    final reply = await _send(method, _uri(path, query), token: apiKey, body: body);
    final json = reply.json;
    switch (reply.status) {
      case 0:
        throw HindsightException('Could not reach $url. Is this phone on the same network (Tailscale)?');
      case 401 || 403:
        throw const HindsightException('The Hindsight server refused the API key.');
      case >= 200 && < 300:
        return json is Map ? json.cast<String, dynamic>() : const {};
      default:
        final detail = json is Map ? json['detail'] : null;
        throw HindsightException('The Hindsight server said ${reply.status}${detail is String ? ': $detail' : ''}');
    }
  }

  /// Checks the server answers and takes the key; says whether the bank is
  /// there yet.
  Future<HindsightCheck> test() async {
    final health = await _send('GET', _uri('/health'));
    if (health.status == 0) {
      throw HindsightException('Could not reach $url. Is this phone on the same network (Tailscale)?');
    }
    if (health.status != 200) throw HindsightException('$url is not a Hindsight server (health said ${health.status}).');
    final json = await _call('GET', '/v1/default/banks', query: {'limit': '500'});
    final banks = [for (final b in (json['banks'] as List? ?? const [])) if (b is Map) '${b['bank_id']}'];
    return HindsightCheck(bankExists: banks.contains(bank), banks: banks.length);
  }

  /// The memories that best answer [query].
  Future<List<HindsightMemory>> recall(String query, {String budget = 'mid', int maxTokens = 4096}) async {
    final json = await _call('POST', '$_bankPath/memories/recall', body: {
      'query': query,
      'budget': budget,
      'max_tokens': maxTokens,
    });
    return [
      for (final r in (json['results'] as List? ?? const []))
        if (r is Map) HindsightMemory.fromJson(r.cast<String, dynamic>()),
    ];
  }

  /// The bank's memories, a page at a time, newest first; with [search],
  /// only those whose text has it.
  Future<({List<HindsightMemory> items, int total})> recent({int limit = 50, int offset = 0, String? search}) async {
    final json = await _call('GET', '$_bankPath/memories/list', query: {
      'limit': '$limit',
      'offset': '$offset',
      if (search != null && search.trim().isNotEmpty) 'q': search.trim(),
    });
    final items = [
      for (final r in (json['items'] as List? ?? const []))
        if (r is Map) HindsightMemory.fromJson(r.cast<String, dynamic>()),
    ];
    return (items: items, total: (json['total'] as num?)?.toInt() ?? items.length);
  }

  /// Keeps [content] in the bank. The server takes it in in the
  /// background: returns that operation's id.
  Future<String> retain(String content, {String context = 'Added from the Multiplex app', List<String> tags = const ['from:multiplex-phone']}) async {
    final json = await _call('POST', '$_bankPath/memories', body: {
      'items': [
        {
          'content': content,
          'context': context,
          'document_id': 'multiplex-phone:${DateTime.now().toUtc().microsecondsSinceEpoch}',
          'tags': tags,
        },
      ],
      'async': true,
    });
    final ids = json['operation_ids'];
    return (json['operation_id'] ?? (ids is List && ids.isNotEmpty ? ids.first : '')) as String? ?? '';
  }

  /// The bank's background work, newest first; with [waitingOnly], only
  /// what has not finished.
  Future<List<HindsightOperation>> operations({bool waitingOnly = false, int limit = 50}) async {
    Future<List<HindsightOperation>> fetch(String? status) async {
      final json = await _call('GET', '$_bankPath/operations', query: {
        'limit': '$limit',
        'status': ?status,
      });
      return [
        for (final o in (json['operations'] as List? ?? const []))
          if (o is Map) HindsightOperation.fromJson(o.cast<String, dynamic>()),
      ];
    }

    if (!waitingOnly) return fetch(null);
    final both = await Future.wait([fetch('pending'), fetch('processing')]);
    final all = [...both[0], ...both[1]]..sort((a, b) => (b.created ?? DateTime(0)).compareTo(a.created ?? DateTime(0)));
    return all;
  }

  static Future<HindsightReply> _https(String method, Uri uri, {String? token, Map<String, dynamic>? body}) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final request = await client.openUrl(method, uri).timeout(timeout);
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      if (token != null && token.isNotEmpty) request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      if (body != null) {
        request.headers.contentType = ContentType.json;
        request.add(utf8.encode(jsonEncode(body)));
      }
      final response = await request.close().timeout(timeout);
      final text = await response.transform(utf8.decoder).join().timeout(timeout);
      Object? json;
      try {
        json = text.isEmpty ? null : jsonDecode(text);
      } on FormatException {
        json = null;
      }
      return (status: response.statusCode, json: json);
    } on SocketException {
      return (status: 0, json: null);
    } on TimeoutException {
      return (status: 0, json: null);
    } on HandshakeException {
      return (status: 0, json: null);
    } on HttpException {
      return (status: 0, json: null);
    } finally {
      client.close(force: true);
    }
  }
}

/// One AI tool on a computer and whether Hindsight is wired into it.
class HindsightTool {
  const HindsightTool({required this.id, required this.label, this.installed = false, this.supported = true, this.wired = false});

  final String id;
  final String label;
  final bool installed;

  /// Hindsight's installer can wire it (Gemini CLI, for one, it cannot).
  final bool supported;
  final bool wired;

  factory HindsightTool.fromJson(Map<String, dynamic> j) => HindsightTool(
    id: j['id'] as String? ?? '',
    label: j['label'] as String? ?? '',
    installed: j['installed'] == true,
    supported: j['supported'] != false,
    wired: j['wired'] == true,
  );
}

/// What `multiplex-agent hindsight status` says about a computer. It never
/// carries the key, only whether there is one.
class HindsightHostStatus {
  const HindsightHostStatus({
    this.configured = false,
    this.server = '',
    this.bank = '',
    this.hasKey = false,
    this.private = false,
    this.reachable,
    this.auth = 'unknown',
    this.tools = const [],
    this.log = '',
  });

  final bool configured;
  final String server;
  final String bank;
  final bool hasKey;

  /// Its config file is readable by the user only.
  final bool private;

  /// Null when not asked.
  final bool? reachable;

  /// "ok", "denied" or "unknown".
  final String auth;
  final List<HindsightTool> tools;

  /// The installer's last lines, after a setup.
  final String log;

  List<HindsightTool> get wired => [for (final t in tools) if (t.wired) t];

  /// Installed here, Hindsight can wire it, and it is not wired yet.
  List<HindsightTool> get unwired => [for (final t in tools) if (t.installed && t.supported && !t.wired) t];

  /// Set up for [url] and [bank], as the phone has it.
  bool matches(String url, String bank) => configured && server == url && this.bank == bank && hasKey;

  factory HindsightHostStatus.fromJson(Map<String, dynamic> j) => HindsightHostStatus(
    configured: j['configured'] == true,
    server: j['server'] as String? ?? '',
    bank: j['bank'] as String? ?? '',
    hasKey: j['token'] == true,
    private: j['private'] == true,
    reachable: j['reachable'] is bool ? j['reachable'] as bool : null,
    auth: j['auth'] as String? ?? 'unknown',
    tools: [
      for (final t in (j['tools'] as List? ?? const []))
        if (t is Map) HindsightTool.fromJson(t.cast<String, dynamic>()),
    ],
    log: j['log'] as String? ?? '',
  );
}
