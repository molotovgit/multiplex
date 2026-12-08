import '../data/models.dart';

/// Where Claude's memory is kept between machines.
enum MemoryHub {
  /// Not chosen yet, or the user skipped it.
  none('Not set up'),

  /// A private GitHub repository.
  github('GitHub repository'),

  /// A bare git repository on one of the user's own servers.
  vps('Your server');

  const MemoryHub(this.label);

  final String label;
}

/// When Claude's questions and permission prompts come to the phone.
enum RelayMode {
  /// Whenever the app is watching the computer.
  always('Always', 'Questions come to the phone while Multiplex is open'),

  /// Only while the computer's screen is locked (you are away from it).
  locked('When the computer is locked', 'At the desk you answer in the terminal'),

  /// Never: Claude always asks in the terminal.
  off('Off', 'The AI always asks in the terminal');

  const RelayMode(this.label, this.detail);

  final String label;
  final String detail;
}

/// The Omarchy companion: Claude memory sync, the question relay and the
/// computers set up for it. Saved in the vault, so it is encrypted and part
/// of backups.
class CompanionSettings {
  const CompanionSettings({
    this.onboarded = false,
    this.hub = MemoryHub.none,
    this.repository = '',
    this.hubHostId,
    this.hubPath = '~/multiplex-memory.git',
    this.syncKeyId,
    this.memorySync = true,
    this.syncSessions = true,
    this.relay = RelayMode.always,
    this.machines = const [],
    this.rootPasswords = const {},
  });

  /// The first-run setup was finished or skipped.
  final bool onboarded;
  final MemoryHub hub;

  /// For GitHub: "owner/name".
  final String repository;

  /// For a server: the saved host that keeps the hub.
  final String? hubHostId;

  /// For a server: the repository's folder there.
  final String hubPath;

  /// The keychain key every computer uses to reach the hub. Null uses each
  /// computer's own git access.
  final String? syncKeyId;

  /// Keep Claude's memory in step on every computer.
  final bool memorySync;

  /// Also carry Claude sessions, so work continues on another computer.
  final bool syncSessions;
  final RelayMode relay;

  /// Hosts with the companion agent installed.
  final List<String> machines;

  /// Root passwords per host id, handed to sudo only after a fingerprint.
  final Map<String, String> rootPasswords;

  static final _repoPattern = RegExp(r'^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$');

  /// Whether [text] reads as a GitHub "owner/name".
  static bool validRepository(String text) => _repoPattern.hasMatch(text.trim());

  /// "owner/name" from a pasted repository link, or the text as typed.
  static String repositoryFrom(String text) {
    final t = text.trim().replaceFirst(RegExp(r'\.git$'), '');
    final m = RegExp(r'github\.com[:/]+([^/\s]+/[^/\s]+)$').firstMatch(t);
    return m?.group(1) ?? t;
  }

  /// The git address computers push to, or null when there is no hub yet.
  /// [hubHost] is the saved host for a server hub.
  String? remoteUrl(Host? hubHost) {
    switch (hub) {
      case MemoryHub.none:
        return null;
      case MemoryHub.github:
        return validRepository(repository) ? 'git@github.com:$repository.git' : null;
      case MemoryHub.vps:
        if (hubHost == null) return null;
        final user = hubHost.username.isEmpty ? '' : '${hubHost.username}@';
        final path = hubPath.startsWith('/') ? hubPath : '/${hubPath.startsWith('~') ? hubPath : '~/$hubPath'}';
        return 'ssh://$user${hubHost.address}:${hubHost.port}$path';
    }
  }

  bool isMachine(String hostId) => machines.contains(hostId);

  CompanionSettings copyWith({
    bool? onboarded,
    MemoryHub? hub,
    String? repository,
    String? Function()? hubHostId,
    String? hubPath,
    String? Function()? syncKeyId,
    bool? memorySync,
    bool? syncSessions,
    RelayMode? relay,
    List<String>? machines,
    Map<String, String>? rootPasswords,
  }) => CompanionSettings(
    onboarded: onboarded ?? this.onboarded,
    hub: hub ?? this.hub,
    repository: repository ?? this.repository,
    hubHostId: hubHostId != null ? hubHostId() : this.hubHostId,
    hubPath: hubPath ?? this.hubPath,
    syncKeyId: syncKeyId != null ? syncKeyId() : this.syncKeyId,
    memorySync: memorySync ?? this.memorySync,
    syncSessions: syncSessions ?? this.syncSessions,
    relay: relay ?? this.relay,
    machines: machines ?? this.machines,
    rootPasswords: rootPasswords ?? this.rootPasswords,
  );

  CompanionSettings withMachine(String hostId) => isMachine(hostId) ? this : copyWith(machines: [...machines, hostId]);

  CompanionSettings withRootPassword(String hostId, String? password) {
    final next = Map.of(rootPasswords);
    if (password == null || password.isEmpty) {
      next.remove(hostId);
    } else {
      next[hostId] = password;
    }
    return copyWith(rootPasswords: next);
  }

  /// Forgets everything tied to a deleted host.
  CompanionSettings withoutHost(String hostId) => copyWith(
    machines: machines.where((id) => id != hostId).toList(),
    rootPasswords: Map.of(rootPasswords)..remove(hostId),
    hubHostId: hubHostId == hostId ? () => null : null,
    hub: hubHostId == hostId ? MemoryHub.none : null,
  );

  Map<String, dynamic> toJson() => {
    'onboarded': onboarded,
    'hub': hub.name,
    'repository': repository,
    'hubHostId': hubHostId,
    'hubPath': hubPath,
    'syncKeyId': syncKeyId,
    'memorySync': memorySync,
    'syncSessions': syncSessions,
    'relay': relay.name,
    'machines': machines,
    'rootPasswords': rootPasswords,
  };

  factory CompanionSettings.fromJson(Map<String, dynamic> j) => CompanionSettings(
    onboarded: Json.boolean(j, 'onboarded', false),
    hub: MemoryHub.values.asNameMap()[j['hub']] ?? MemoryHub.none,
    repository: Json.str(j, 'repository'),
    hubHostId: Json.strOrNull(j, 'hubHostId'),
    hubPath: Json.str(j, 'hubPath', '~/multiplex-memory.git'),
    syncKeyId: Json.strOrNull(j, 'syncKeyId'),
    memorySync: Json.boolean(j, 'memorySync', true),
    syncSessions: Json.boolean(j, 'syncSessions', true),
    relay: RelayMode.values.asNameMap()[j['relay']] ?? RelayMode.always,
    machines: j['machines'] is List ? (j['machines'] as List).whereType<String>().toList() : const [],
    rootPasswords: j['rootPasswords'] is Map
        ? {
            for (final e in (j['rootPasswords'] as Map).entries)
              if (e.key is String && e.value is String) e.key as String: e.value as String,
          }
        : const {},
  );
}
