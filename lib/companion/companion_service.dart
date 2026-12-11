import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../data/models.dart';
import '../data/vault_store.dart';
import '../sessions/session_manager.dart';
import 'companion_agent.dart';
import 'companion_requests.dart';
import 'companion_settings.dart';
import 'hindsight.dart';

/// Posts a phone notification.
typedef PostNotice = Future<void> Function(CompanionNotice notice);

/// The Omarchy companion while the app runs: watches every connected
/// computer that has the agent for Claude's questions, sets computers up
/// (Hindsight memory included), and keeps the companion settings in one
/// place.
class CompanionService extends ChangeNotifier {
  CompanionService(
    this._store,
    this._sessions, {
    Future<String> Function()? loadScript,
    PostNotice? notify,
    this.retryDelay = const Duration(seconds: 10),
    this.pollGap = const Duration(seconds: 1),
  }) : _loadScript = loadScript ?? (() => rootBundle.loadString(CompanionAgent.asset)),
       _notify = notify ?? _postOnPhone {
    _sessions.addListener(_followSessions);
    _store.addListener(_followSessions);
    _followSessions();
  }

  final VaultStore _store;
  final SessionManager _sessions;
  final Future<String> Function() _loadScript;
  final PostNotice _notify;

  /// How long a watcher waits after an error before asking again.
  final Duration retryDelay;

  /// The least time between two asks of one computer.
  final Duration pollGap;

  static const _maxBytes = 1024 * 1024;
  static const _channel = MethodChannel('multiplex/sessions');

  /// Watchers per live session id.
  final _watchers = <String, _Watcher>{};
  final _pending = <String, List<CompanionRequest>>{};

  /// Watchers started for live sessions, which end with them.
  final _fromSessions = <String>{};
  bool _disposed = false;

  CompanionSettings get settings => _store.companion;

  /// Everything waiting for an answer, oldest first.
  List<CompanionRequest> get pending =>
      [for (final list in _pending.values) ...list]..sort((a, b) => a.created.compareTo(b.created));

  /// Computers being watched for questions right now, by host id.
  Set<String> get watching => {for (final w in _watchers.values) w.hostId};

  /// The agent on every connected companion computer, by host id: each
  /// open session to one, and every computer being watched.
  Map<String, CompanionAgent> get connectedAgents => {
    for (final s in _sessions.sessions)
      if (settings.isMachine(s.host.id)) s.host.id: agentFor(s),
    for (final w in _watchers.values) w.hostId: w.agent,
  };

  final _statuses = <String, AgentStatus>{};

  /// The last status heard from each computer, by host id.
  Map<String, AgentStatus> get statuses => Map.unmodifiable(_statuses);

  /// Remembers what [hostId]'s agent last reported.
  void noteStatus(String hostId, AgentStatus status) {
    _statuses[hostId] = status;
    if (!_disposed) notifyListeners();
  }

  /// Asks every connected computer for its status.
  Future<void> refreshStatuses() async {
    await Future.wait([
      for (final MapEntry(key: id, value: agent) in connectedAgents.entries)
        agent.status().then((s) => _statuses[id] = s).then<void>((_) {}, onError: (_) {}),
    ]);
    if (!_disposed) notifyListeners();
  }

  /// Syncs the sessions on every connected computer, one after another (each
  /// brings in what the one before shared). Returns how many synced, and
  /// why the others did not, as "computer: reason".
  Future<({int synced, List<String> failed})> syncAll() async {
    var synced = 0;
    final failed = <String>[];
    for (final MapEntry(key: id, value: agent) in connectedAgents.entries) {
      try {
        await agent.sync();
        synced++;
      } catch (e) {
        failed.add('${_store.host(id)?.title ?? id}: $e');
      }
    }
    await refreshStatuses();
    return (synced: synced, failed: failed);
  }

  /// The agent on a live session's computer.
  CompanionAgent agentFor(LiveSession session) => CompanionAgent(
    (command) => session.ssh.exec(command: command, maxBytes: _maxBytes),
    writeSecret: (path, text) async {
      final files = await session.ssh.openFiles();
      final full = '${await files.home()}/$path';
      final part = '$full.part';
      await files.writeText(path: part, text: text);
      await files.setPermissions(path: part, mode: 384); // 0600
      await files.rename(from: part, to: full);
    },
  );

  Future<CompanionAgent> _installableAgent(LiveSession session) async => CompanionAgent(
    (command) => session.ssh.exec(command: command, maxBytes: _maxBytes),
    script: await _loadScript(),
  );

  void _followSessions() {
    if (_disposed) return;
    final wanted = {
      for (final s in _sessions.sessions)
        if (settings.relay != RelayMode.off && settings.isMachine(s.host.id)) s.id: s,
    };
    for (final id in _fromSessions.difference(wanted.keys.toSet())) {
      unwatch(id);
    }
    for (final entry in wanted.entries) {
      if (_watchers.containsKey(entry.key)) continue;
      _fromSessions.add(entry.key);
      watch(entry.key, entry.value.host.id, agentFor(entry.value));
    }
  }

  /// Starts asking [agent] for questions, under [key], until [unwatch].
  void watch(String key, String hostId, CompanionAgent agent) {
    final watcher = _Watcher(key, hostId, agent);
    _watchers[key] = watcher;
    unawaited(_loop(watcher));
  }

  void unwatch(String key) {
    _fromSessions.remove(key);
    final watcher = _watchers.remove(key);
    if (watcher == null) return;
    watcher.stopped = true;
    if (_pending.remove(key) != null) notifyListeners();
  }

  Future<void> _loop(_Watcher w) async {
    while (!w.stopped && !_disposed) {
      final started = DateTime.now();
      try {
        final batch = await w.agent.waitInbox(known: w.known);
        if (w.stopped || _disposed) return;
        _take(w, batch);
      } catch (_) {
        if (w.stopped || _disposed) return;
        await Future<void>.delayed(retryDelay);
        continue;
      }
      final left = pollGap - DateTime.now().difference(started);
      if (left > Duration.zero) await Future<void>.delayed(left);
    }
  }

  void _take(_Watcher w, InboxBatch batch) {
    w.known = {for (final r in batch.requests) r.id};
    w.answered.retainAll(w.known);
    final before = {for (final r in _pending[w.key] ?? const <CompanionRequest>[]) r.id};
    final now = [
      for (final r in batch.requests)
        if (!w.answered.contains(r.id)) r.withHost(w.hostId),
    ];
    final fresh = now.where((r) => !before.contains(r.id)).toList();
    final changed = fresh.isNotEmpty || now.length != before.length;
    _pending[w.key] = now;
    // Each waiting request gets its own notification, with answer buttons,
    // from CompanionNotices; only the computer's heads-ups are posted here.
    for (final n in batch.notices) {
      _notify(n.withHost(w.hostId));
    }
    if (changed) notifyListeners();
  }

  /// Sends [answer] to the computer [request] came from.
  Future<void> answer(CompanionRequest request, Map<String, dynamic> answer) async {
    final entry = _watchers.entries.where((e) => e.value.hostId == request.hostId).firstOrNull;
    if (entry == null) throw const AgentError('That computer is no longer connected.');
    final watcher = entry.value;
    watcher.answered.add(request.id);
    _pending[entry.key]?.removeWhere((r) => r.id == request.id);
    notifyListeners();
    await watcher.agent.answer(request.id, answer);
  }

  /// The saved root password for [hostId], if any.
  String? rootPassword(String hostId) => settings.rootPasswords[hostId];

  void saveRootPassword(String hostId, String? password) =>
      _store.updateCompanion(settings.withRootPassword(hostId, password));

  void update(CompanionSettings next) => _store.updateCompanion(next);

  /// Installs (or updates) the agent on [session]'s computer, hands it the
  /// sync key and the current settings, and adds it to the companion
  /// computers. Also how changed settings reach a computer. Returns the first
  /// sync's result (with "ok" false and "error" when the hub was not
  /// reachable: the computer is set up all the same).
  Future<Map<String, dynamic>> enroll(LiveSession session) async {
    final agent = await _installableAgent(session);
    await agent.install();
    final key = _store.keys.where((k) => k.id == settings.syncKeyId).firstOrNull;
    if (key != null) await agent.storeKey(key.privatePem);
    final result = await agent.setup(
      machine: session.host.title,
      settings: settings,
      remote: settings.remoteUrl(_store.host(settings.hubHostId)),
      hasKey: key != null,
      root: settings.rootPasswords.containsKey(session.host.id),
    );
    // With root on, sudo should ask the phone at once rather than wait for
    // the computer's fingerprint reader first. Done once; later setups see
    // the rule in place.
    final password = rootPassword(session.host.id);
    if (password != null && result['root_pam'] == false) {
      try {
        await agent.enableRootRule(password);
      } catch (_) {
        // sudo then works as before; the next setup tries again.
      }
    }
    _store.updateCompanion(settings.withMachine(session.host.id));
    return result;
  }

  /// Hands changed settings (sync on or off, sessions, relay) to every
  /// connected companion computer. Returns how many could not be reached.
  Future<int> pushSettings() async {
    var failed = 0;
    for (final session in _sessions.sessions.where((s) => settings.isMachine(s.host.id)).toList()) {
      try {
        await enroll(session);
      } catch (_) {
        failed++;
      }
    }
    return failed;
  }

  /// Prepares the hub repository on the server that keeps it.
  Future<void> prepareHub(LiveSession hubSession, StoredKey key) async {
    final agent = await _installableAgent(hubSession);
    await agent.install();
    await agent.hubInit(settings.hubPath, key.publicOpenssh);
  }

  /// The phone's own line to the Hindsight server, or null before it is set
  /// up.
  HindsightClient? get hindsight {
    final s = settings;
    return s.hasHindsight ? HindsightClient(url: s.hindsightUrl, apiKey: s.hindsightKey, bank: s.hindsightBank) : null;
  }

  /// Takes the companion off a computer: the AI tools' hooks are removed
  /// there.
  Future<void> remove(LiveSession session) async {
    try {
      await agentFor(session).uninstall();
    } finally {
      _store.updateCompanion(
        settings.copyWith(machines: settings.machines.where((id) => id != session.host.id).toList()),
      );
    }
  }

  static const _notices = MethodChannel('multiplex/companion-notices');

  /// An AI that finished or waits on a choice gets one notification per
  /// session, which opens that AI's terminal; other heads-ups go out as a
  /// finished command's would.
  static Future<void> _postOnPhone(CompanionNotice n) async {
    try {
      if (n.opensAi) {
        await _notices.invokeMethod<void>('finished', {
          'tag': '${n.hostId}/${n.sessionId}',
          'asks': n.asks,
          'title': n.title,
          'machine': n.machine,
          'body': plainText(n.body),
          'hostId': n.hostId,
          'sessionId': n.sessionId,
          'agent': n.agent,
          'cwd': n.cwd,
        });
      } else {
        await _channel.invokeMethod<void>('notifyDone', {'title': n.title, 'body': plainText(n.body)});
      }
    } on MissingPluginException {
      // Desktop and test builds have no handler.
    } on PlatformException {
      // A notification is never worth an error.
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _sessions.removeListener(_followSessions);
    _store.removeListener(_followSessions);
    for (final w in _watchers.values) {
      w.stopped = true;
    }
    _watchers.clear();
    super.dispose();
  }
}

class _Watcher {
  _Watcher(this.key, this.hostId, this.agent);

  final String key;
  final String hostId;
  final CompanionAgent agent;
  bool stopped = false;

  /// The ids the computer listed last time.
  Set<String> known = {};

  /// Answered here but maybe still listed by the computer for a moment.
  final answered = <String>{};
}
