import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../data/vault_store.dart';
import 'companion_requests.dart';
import 'companion_service.dart';
import 'companion_settings.dart';

/// One button of a request's notification.
class NoticeAction {
  const NoticeAction(this.key, this.label, {this.unlock = false, this.reply = false});

  /// What names it in the answer: `choice:<n>`, `reply`, `allow`, `deny`,
  /// or `open` (opens the inbox in the app, answers nothing).
  final String key;
  final String label;

  /// Android asks for the phone's unlock before it acts (API 31+).
  final bool unlock;

  /// Takes typed text (a RemoteInput).
  final bool reply;

  Map<String, Object> toMap() => {'key': key, 'label': label, 'unlock': unlock, 'reply': reply};
}

/// What the phone shows for one waiting request.
class RequestNotice {
  const RequestNotice({
    required this.tag,
    required this.requestId,
    required this.hostId,
    required this.version,
    required this.title,
    required this.body,
    this.actions = const [],
  });

  /// One notification per request, on every computer.
  final String tag;
  final String requestId;
  final String hostId;

  /// What the request said when shown: an answer only goes to the request
  /// as it was shown.
  final String version;
  final String title;
  final String body;
  final List<NoticeAction> actions;

  /// Android shows three buttons at most, Reply counted.
  static const mostChoices = 3;
  static const buttonChars = 28;

  /// The only text shown while the app lock is on.
  static const lockedTitle = 'Your AI needs you';

  static String tagOf(CompanionRequest r) => '${r.hostId}/${r.id}';

  /// A choice's words as a button carries them.
  static String onButton(String label) =>
      label.length <= buttonChars ? label : '${label.substring(0, buttonChars - 1).trimRight()}…';

  /// A short, stable fingerprint of what [r] asks (FNV-1a over its JSON).
  static String versionOf(CompanionRequest r) {
    final text = jsonEncode([
      r.kind.name,
      r.tool,
      r.detail,
      [
        for (final q in r.questions) [q.question, q.multiSelect, for (final o in q.options) o.label],
      ],
    ]);
    var hash = 0x811c9dc5;
    for (final unit in utf8.encode(text)) {
      hash = ((hash ^ unit) * 0x01000193) & 0xffffffff;
    }
    return hash.toRadixString(16);
  }

  static const _open = NoticeAction('open', 'Open');

  /// The notification for [r]. With [appLock] on it says only that the AI
  /// waits, and the one way to act is to open the (locked) app. Root
  /// requests are never answered from a notification: only the app's
  /// fingerprint flow approves them.
  factory RequestNotice.of(CompanionRequest r, {required bool appLock}) {
    RequestNotice make(String title, String body, List<NoticeAction> actions) => RequestNotice(
      tag: tagOf(r),
      requestId: r.id,
      hostId: r.hostId,
      version: versionOf(r),
      title: title,
      body: body,
      actions: actions,
    );
    if (appLock) return make(lockedTitle, '', const [_open]);
    final where = r.cwd.isEmpty ? r.machine : '${r.machine} · ${r.cwd}';
    switch (r.kind) {
      case RequestKind.question:
        // Only one question can be answered with one tap or one reply.
        if (r.questions.length != 1) return make('AI on ${r.machine}', '${plainText(r.title)}\n$where', const [_open]);
        final q = r.questions.single;
        final choices = q.options.take(mostChoices - 1).toList();
        return make('AI on ${r.machine}', '${plainText(q.question)}\n$where', [
          for (var i = 0; i < choices.length; i++) NoticeAction('choice:$i', onButton(choices[i].label), unlock: true),
          const NoticeAction('reply', 'Reply', unlock: true, reply: true),
        ]);
      case RequestKind.permission:
        return make(r.title, [r.description, r.detail, where].where((s) => s.isNotEmpty).join('\n'), const [
          NoticeAction('deny', 'Deny', unlock: true),
          NoticeAction('allow', 'Allow', unlock: true),
        ]);
      case RequestKind.sudo:
        return make(r.title, [r.detail.isEmpty ? 'sudo' : r.detail, where].join('\n'), const [_open]);
    }
  }

  /// The answer [key] (with [text] for a reply) gives [r], as the in-app
  /// sheet would send it; null when [key] is not an answer [r] accepts
  /// from a notification.
  static Map<String, dynamic>? answerFor(CompanionRequest r, String key, String? text) {
    switch (r.kind) {
      case RequestKind.question:
        if (r.questions.length != 1) return null;
        final q = r.questions.single;
        if (key == 'reply') {
          final typed = text?.trim() ?? '';
          return typed.isEmpty ? null : CompanionRequest.answers({q.question: typed});
        }
        if (!key.startsWith('choice:')) return null;
        final i = int.tryParse(key.substring(7));
        if (i == null || i < 0 || i >= q.options.length || i >= mostChoices - 1) return null;
        return CompanionRequest.answers({q.question: q.options[i].label});
      case RequestKind.permission:
        return switch (key) {
          'allow' => CompanionRequest.allow(),
          'deny' => CompanionRequest.deny(),
          _ => null,
        };
      case RequestKind.sudo:
        return null;
    }
  }

  Map<String, Object> toMap() => {
    'tag': tag,
    'requestId': requestId,
    'hostId': hostId,
    'version': version,
    'title': title,
    'body': body,
    'actions': [for (final a in actions) a.toMap()],
  };

  @override
  bool operator ==(Object other) => other is RequestNotice && mapEquals(_flat, other._flat);

  Map<String, Object> get _flat => {...toMap(), 'actions': jsonEncode(toMap()['actions'])};

  @override
  int get hashCode => Object.hash(tag, version, title, body, actions.length);
}

/// A button pressed, or a reply typed, in a request's notification.
class NoticeAnswer {
  const NoticeAnswer({
    required this.tag,
    required this.requestId,
    required this.hostId,
    required this.version,
    required this.key,
    this.text,
  });

  final String tag;
  final String requestId;
  final String hostId;
  final String version;
  final String key;
  final String? text;

  static NoticeAnswer? parse(Object? raw) {
    if (raw is! Map) return null;
    final (tag, id, host, version, key, text) =
        (raw['tag'], raw['requestId'], raw['hostId'], raw['version'], raw['key'], raw['text']);
    if (tag is! String || id is! String || host is! String || version is! String || key is! String) return null;
    if (tag.isEmpty || id.isEmpty) return null;
    return NoticeAnswer(
      tag: tag,
      requestId: id,
      hostId: host,
      version: version,
      key: key,
      text: text is String ? text : null,
    );
  }
}

/// The phone's notifications. Tests pass a stand-in.
abstract class NoticePlatform {
  Future<void> post(RequestNotice notice);

  /// A plain note under [tag] (no buttons; a tap opens the inbox).
  Future<void> note(String tag, String title, String body);
  Future<void> withdraw(String tag);

  /// Takes back every request notification (left over from an earlier run).
  Future<void> clear();

  /// Android 13+: asks for permission to post notifications.
  Future<void> askPermission();
  void listen(Future<void> Function(NoticeAnswer answer) onAnswer);
  void stop();
}

/// Android's notifications (see `CompanionNotices.kt`).
class PhoneNoticePlatform implements NoticePlatform {
  PhoneNoticePlatform([this._channel = const MethodChannel('multiplex/companion-notices')]);

  final MethodChannel _channel;

  Future<void> _call(String method, [Object? arguments]) async {
    try {
      await _channel.invokeMethod<void>(method, arguments);
    } on MissingPluginException {
      // Desktop and test builds have no notifications.
    } on PlatformException {
      // A notification is never worth an error.
    }
  }

  @override
  Future<void> post(RequestNotice notice) => _call('post', notice.toMap());

  @override
  Future<void> note(String tag, String title, String body) =>
      _call('note', {'tag': tag, 'title': title, 'body': body});

  @override
  Future<void> withdraw(String tag) => _call('withdraw', {'tag': tag});

  @override
  Future<void> clear() => _call('clear');

  @override
  Future<void> askPermission() => _call('askPermission');

  /// Opens Android's settings for the "Your AI needs you" notifications,
  /// where their sound is picked for Multiplex alone.
  Future<void> openSoundSettings() => _call('soundSettings');

  @override
  void listen(Future<void> Function(NoticeAnswer answer) onAnswer) {
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'answer') throw MissingPluginException();
      final answer = NoticeAnswer.parse(call.arguments);
      if (answer != null) await onAnswer(answer);
      return null;
    });
  }

  @override
  void stop() => _channel.setMethodCallHandler(null);
}

/// Keeps one notification per waiting request, posted while it waits and
/// taken back once it is answered anywhere (or the computer withdrew it),
/// and answers from them through [CompanionService.answer], the same path
/// as the inbox sheet.
class CompanionNotices {
  CompanionNotices(this._companion, this._store, {NoticePlatform? platform})
    : _platform = platform ?? PhoneNoticePlatform() {
    _active = _isActive;
    _appLock = _store.settings.appLock;
    _platform.listen(handle);
    unawaited(_platform.clear());
    _companion.addListener(_sync);
    _store.addListener(_followSettings);
    _sync();
  }

  final CompanionService _companion;
  final VaultStore _store;
  final NoticePlatform _platform;

  /// What is shown, by tag.
  final _shown = <String, RequestNotice>{};
  late bool _active;
  late bool _appLock;
  bool _disposed = false;

  bool get _isActive => _store.companion.relay != RelayMode.off && _store.companion.machines.isNotEmpty;

  void _followSettings() {
    if (_disposed) return;
    final active = _isActive;
    // Turned on: the moment to ask to post notifications, not app start.
    if (active && !_active) unawaited(_platform.askPermission());
    _active = active;
    if (_store.settings.appLock != _appLock) {
      _appLock = _store.settings.appLock;
      _sync();
    }
  }

  void _sync() {
    if (_disposed) return;
    final want = {
      for (final r in _companion.pending) RequestNotice.tagOf(r): RequestNotice.of(r, appLock: _appLock),
    };
    for (final tag in _shown.keys.where((t) => !want.containsKey(t)).toList()) {
      _shown.remove(tag);
      unawaited(_platform.withdraw(tag));
    }
    for (final MapEntry(key: tag, value: notice) in want.entries) {
      if (_shown[tag] == notice) continue;
      _shown[tag] = notice;
      unawaited(_platform.post(notice));
    }
  }

  /// An answer given in a notification. It goes only to the exact request
  /// that was shown, while that still waits; anything else is dropped.
  Future<void> handle(NoticeAnswer a) async {
    if (_disposed) return;
    final request = _companion.pending.where((r) => r.id == a.requestId && r.hostId == a.hostId).firstOrNull;
    if (request == null) {
      _shown.remove(a.tag);
      await _platform.withdraw(a.tag);
      return;
    }
    final answer = _appLock || RequestNotice.versionOf(request) != a.version
        ? null
        : RequestNotice.answerFor(request, a.key, a.text);
    if (answer == null) {
      // Changed since, locked since, or not answerable here: show it as it
      // is now, and answer nothing.
      final now = RequestNotice.of(request, appLock: _appLock);
      _shown[a.tag] = now;
      await _platform.post(now);
      return;
    }
    try {
      // Takes it off [pending] at once, which withdraws the notification.
      await _companion.answer(request, answer);
    } catch (e) {
      await _platform.note(a.tag, 'Not sent', 'Could not answer: $e');
    }
  }

  void dispose() {
    _disposed = true;
    _companion.removeListener(_sync);
    _store.removeListener(_followSettings);
    _platform.stop();
  }
}
