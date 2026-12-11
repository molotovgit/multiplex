import '../data/models.dart';

/// Where AI sessions are kept between machines, so work started on one
/// continues on another ("Continue work"). Memory is not kept here: that is
/// the Hindsight server's.
enum SessionsHub {
  /// Not chosen yet, or the user skipped it.
  none('Not set up'),

  /// A private GitHub repository.
  github('GitHub repository'),

  /// A bare git repository on one of the user's own servers.
  vps('Your server');

  const SessionsHub(this.label);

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

/// The Omarchy companion: the Hindsight memory server, the sessions hub,
/// the question relay and the computers set up for it. Saved in the vault,
/// so it is encrypted (the Hindsight API key with it) and part of backups.
class CompanionSettings {
  const CompanionSettings({
    this.onboarded = false,
    this.hub = SessionsHub.none,
    this.repository = '',
    this.hubHostId,
    this.hubPath = '~/multiplex-memory.git',
    this.syncKeyId,
    this.syncSessions = true,
    this.hindsightUrl = '',
    this.hindsightBank = defaultBank,
    this.hindsightKey = '',
    this.hindsightMachines = const [],
    this.relay = RelayMode.always,
    this.machines = const [],
    this.rootPasswords = const {},
  });

  /// The first-run setup was finished or skipped.
  final bool onboarded;
  final SessionsHub hub;

  /// For GitHub: "owner/name".
  final String repository;

  /// For a server: the saved host that keeps the hub.
  final String? hubHostId;

  /// For a server: the repository's folder there.
  final String hubPath;

  /// The keychain key every computer uses to reach the hub. Null uses each
  /// computer's own git access.
  final String? syncKeyId;

  /// Carry AI sessions through the hub, so work continues on another
  /// computer.
  final bool syncSessions;

  /// The Hindsight server every computer and this phone share the AI
  /// memory on, as http://host:port. Empty until set up.
  final String hindsightUrl;

  /// The memory bank on it: one for every computer and AI tool.
  final String hindsightBank;

  /// Its API key. Goes to a computer only as a private file.
  final String hindsightKey;

  /// Hosts whose AI tools were pointed at the Hindsight server from here.
  final List<String> hindsightMachines;

  static const defaultBank = 'amir';

  /// Whether the Hindsight memory is set up.
  bool get hasHindsight => hindsightUrl.isNotEmpty && hindsightKey.isNotEmpty;

  /// [text] as a server address (http(s)://host[:port], no trailing slash),
  /// or null when it is not one. A bare host gets http://.
  static String? hindsightUrlFrom(String text) {
    var t = text.trim();
    if (t.isEmpty || t.contains(RegExp(r'\s'))) return null;
    if (!t.contains('://')) t = 'http://$t';
    final uri = Uri.tryParse(t);
    if (uri == null || !(uri.scheme == 'http' || uri.scheme == 'https') || uri.host.isEmpty) return null;
    return t.replaceFirst(RegExp(r'/+$'), '');
  }

  static final _bankPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9_.:-]{0,63}$');

  /// Whether [text] is a bank name the computers' agent accepts.
  static bool validBank(String text) => _bankPattern.hasMatch(text);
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
      case SessionsHub.none:
        return null;
      case SessionsHub.github:
        return validRepository(repository) ? 'git@github.com:$repository.git' : null;
      case SessionsHub.vps:
        if (hubHost == null) return null;
        final user = hubHost.username.isEmpty ? '' : '${hubHost.username}@';
        final path = hubPath.startsWith('/') ? hubPath : '/${hubPath.startsWith('~') ? hubPath : '~/$hubPath'}';
        return 'ssh://$user${hubHost.address}:${hubHost.port}$path';
    }
  }

  bool isMachine(String hostId) => machines.contains(hostId);

  CompanionSettings copyWith({
    bool? onboarded,
    SessionsHub? hub,
    String? repository,
    String? Function()? hubHostId,
    String? hubPath,
    String? Function()? syncKeyId,
    bool? syncSessions,
    String? hindsightUrl,
    String? hindsightBank,
    String? hindsightKey,
    List<String>? hindsightMachines,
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
    syncSessions: syncSessions ?? this.syncSessions,
    hindsightUrl: hindsightUrl ?? this.hindsightUrl,
    hindsightBank: hindsightBank ?? this.hindsightBank,
    hindsightKey: hindsightKey ?? this.hindsightKey,
    hindsightMachines: hindsightMachines ?? this.hindsightMachines,
    relay: relay ?? this.relay,
    machines: machines ?? this.machines,
    rootPasswords: rootPasswords ?? this.rootPasswords,
  );

  CompanionSettings withMachine(String hostId) => isMachine(hostId) ? this : copyWith(machines: [...machines, hostId]);

  /// Notes whether [hostId]'s AI tools use the Hindsight memory.
  CompanionSettings withHindsightMachine(String hostId, bool on) {
    final has = hindsightMachines.contains(hostId);
    if (has == on) return this;
    return copyWith(
      hindsightMachines: on ? [...hindsightMachines, hostId] : hindsightMachines.where((id) => id != hostId).toList(),
    );
  }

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
    hindsightMachines: hindsightMachines.where((id) => id != hostId).toList(),
    rootPasswords: Map.of(rootPasswords)..remove(hostId),
    hubHostId: hubHostId == hostId ? () => null : null,
    hub: hubHostId == hostId ? SessionsHub.none : null,
  );

  Map<String, dynamic> toJson() => {
    'onboarded': onboarded,
    'hub': hub.name,
    'repository': repository,
    'hubHostId': hubHostId,
    'hubPath': hubPath,
    'syncKeyId': syncKeyId,
    'syncSessions': syncSessions,
    'hindsightUrl': hindsightUrl,
    'hindsightBank': hindsightBank,
    'hindsightKey': hindsightKey,
    'hindsightMachines': hindsightMachines,
    'relay': relay.name,
    'machines': machines,
    'rootPasswords': rootPasswords,
  };

  factory CompanionSettings.fromJson(Map<String, dynamic> j) => CompanionSettings(
    onboarded: Json.boolean(j, 'onboarded', false),
    hub: SessionsHub.values.asNameMap()[j['hub']] ?? SessionsHub.none,
    repository: Json.str(j, 'repository'),
    hubHostId: Json.strOrNull(j, 'hubHostId'),
    hubPath: Json.str(j, 'hubPath', '~/multiplex-memory.git'),
    syncKeyId: Json.strOrNull(j, 'syncKeyId'),
    // Before Hindsight, "memorySync" off stopped the hub altogether.
    syncSessions: Json.boolean(j, 'syncSessions', true) && Json.boolean(j, 'memorySync', true),
    hindsightUrl: Json.str(j, 'hindsightUrl'),
    hindsightBank: Json.str(j, 'hindsightBank', defaultBank),
    hindsightKey: Json.str(j, 'hindsightKey'),
    hindsightMachines: j['hindsightMachines'] is List
        ? (j['hindsightMachines'] as List).whereType<String>().toList()
        : const [],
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
