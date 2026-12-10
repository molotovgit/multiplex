import 'package:flutter/services.dart';

/// Something Android asked the app to do from outside: a tap on a host in
/// the home-screen widget, files shared from another app, an app shortcut,
/// or a tap on a notification of the AI's waiting questions.
sealed class IncomingAction {
  const IncomingAction();

  /// Reads one action as the native side sends it. Null for anything not
  /// understood.
  static IncomingAction? parse(Object? raw) {
    if (raw is! Map) return null;
    switch (raw['type']) {
      case 'connect':
        final id = raw['hostId'];
        return id is String && id.isNotEmpty ? ConnectAction(id) : null;
      case 'share':
        final files = raw['files'];
        if (files is! List) return null;
        final parsed = [
          for (final f in files)
            if (f is Map && f['name'] is String && f['path'] is String) SharedFile(name: f['name'] as String, path: f['path'] as String),
        ];
        final text = raw['text'];
        final target = raw['target'];
        return parsed.isEmpty
            ? null
            : ShareAction(parsed, text: text is String && text.isNotEmpty ? text : null, targetHostId: target is String && target.isNotEmpty ? target : null);
      case 'shareFailed':
        return const ShareFailedAction();
      case 'go':
        final (id, what) = (raw['hostId'], raw['what']);
        return id is String && id.isNotEmpty && what is String && GoAction.places.contains(what) ? GoAction(id, what) : null;
      case 'inbox':
        return const OpenInboxAction();
      case 'ai':
        String field(String key) => raw[key] is String ? raw[key] as String : '';
        final (host, session) = (field('hostId'), field('sessionId'));
        if (host.isEmpty || session.isEmpty) return null;
        return OpenAiAction(
          hostId: host,
          sessionId: session,
          agent: field('agent'),
          cwd: field('cwd'),
          title: field('title'),
          reply: field('body'),
        );
    }
    return null;
  }
}

/// Open a terminal on a saved host.
class ConnectAction extends IncomingAction {
  const ConnectAction(this.hostId);

  final String hostId;
}

/// Upload these files to a server. The native side has already copied
/// each one into the app's cache, at [SharedFile.path].
class ShareAction extends IncomingAction {
  const ShareAction(this.files, {this.text, this.targetHostId});

  /// The paired computer picked by name in Android's share sheet, if one
  /// was: the share goes straight to it.
  final String? targetHostId;

  final List<SharedFile> files;

  /// Set when text (a link, a note) was shared rather than files; [files]
  /// then holds it as one text file, for servers.
  final String? text;
}

/// A shortcut on the app's icon: straight to a thing on a computer.
class GoAction extends IncomingAction {
  const GoAction(this.hostId, this.what);

  final String hostId;

  /// One of [places].
  final String what;

  static const places = {'agents', 'desktop', 'terminal'};
}

/// Something was shared, but none of it could be read.
class ShareFailedAction extends IncomingAction {
  const ShareFailedAction();
}

/// Show what the AI waits for (the companion inbox).
class OpenInboxAction extends IncomingAction {
  const OpenInboxAction();
}

/// Open the AI whose "finished" notification was tapped.
class OpenAiAction extends IncomingAction {
  const OpenAiAction({
    required this.hostId,
    required this.sessionId,
    this.agent = '',
    this.cwd = '',
    this.title = '',
    this.reply = '',
  });

  final String hostId;
  final String sessionId;

  /// The AI's tool id (`claude`, `codex`).
  final String agent;
  final String cwd;

  /// The notification's title and the reply it showed.
  final String title;
  final String reply;
}

class SharedFile {
  const SharedFile({required this.name, required this.path});

  final String name;
  final String path;
}

/// The channel the native side queues actions on. It says "changed" when
/// a new one is waiting; [take] collects all of them.
class IncomingChannel {
  IncomingChannel([this._channel = const MethodChannel('multiplex/incoming')]);

  final MethodChannel _channel;

  /// Calls [onChanged] whenever the native side has something new.
  void listen(void Function() onChanged) {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'changed') onChanged();
    });
  }

  void stop() => _channel.setMethodCallHandler(null);

  /// The waiting actions (and clears them on the native side).
  Future<List<IncomingAction>> take() async {
    try {
      final raw = await _channel.invokeMethod<List<Object?>>('take');
      return [for (final item in raw ?? const []) ?IncomingAction.parse(item)];
    } on MissingPluginException {
      return const [];
    } on PlatformException {
      return const [];
    }
  }
}
