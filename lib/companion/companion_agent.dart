import 'dart:convert';
import 'dart:io' show gzip;

import '../src/rust/api/ssh_types.dart';
import 'companion_requests.dart';
import 'companion_settings.dart';
import 'hindsight.dart';
import 'live_sessions.dart';

/// Runs one command on the computer and returns what it printed.
typedef RemoteRun = Future<ExecOutput> Function(String command);

/// Writes [text] to [path] (relative to the home folder) on the computer,
/// readable only by the user, appearing all at once. Used for secrets, which
/// must not travel on a command line other users could see.
typedef SecretWriter = Future<void> Function(String path, String text);

/// The agent answered with an error, or could not be reached.
class AgentError implements Exception {
  const AgentError(this.message);

  final String message;

  @override
  String toString() => message;
}

/// What `multiplex-agent status` reports about a computer.
class AgentStatus {
  const AgentStatus({
    required this.version,
    required this.machine,
    required this.hooks,
    required this.claude,
    required this.omarchy,
    required this.lastSync,
    required this.lastError,
    required this.pending,
    this.tools = const [],
    this.tmux = false,
    this.hindsightServer = '',
    this.hindsightBank = '',
    this.hindsightWired = const [],
  });

  final String version;
  final String machine;

  /// Claude Code's hooks are in place.
  final bool hooks;

  /// Claude Code is installed.
  final bool claude;
  final bool omarchy;
  final DateTime? lastSync;

  /// Why the last sync failed; empty when it worked.
  final String lastError;
  final int pending;

  /// The AI tools the companion looks after there, by id.
  final List<String> tools;

  /// AI tools start inside tmux there, so the phone can message them.
  final bool tmux;

  /// The Hindsight server its AI tools keep their memory on; empty when
  /// none (or the agent is older than Hindsight).
  final String hindsightServer;
  final String hindsightBank;

  /// The AI tools Hindsight is wired into there, by id.
  final List<String> hindsightWired;

  /// Its AI tools share the Hindsight memory at [url] in [bank].
  bool usesHindsight(String url, String bank) =>
      hindsightServer.isNotEmpty && hindsightServer == url && hindsightBank == bank && hindsightWired.isNotEmpty;

  /// "Synced 2 min ago" or "Never synced".
  String syncLabel({DateTime? now}) => lastSync == null ? 'Never synced' : 'Synced ${ago(lastSync!, now: now)}';

  factory AgentStatus.fromJson(Map<String, dynamic> j) {
    final config = j['config'];
    final hindsight = j['hindsight'] is Map ? (j['hindsight'] as Map).cast<String, dynamic>() : const <String, dynamic>{};
    return AgentStatus(
      version: j['version'] as String? ?? '',
      machine: j['machine'] as String? ?? '',
      hooks: j['hooks'] == true,
      claude: j['claude'] == true,
      omarchy: j['omarchy'] == true,
      lastSync: _time(j['last_sync']),
      lastError: (j['last_sync_error'] ?? j['last_error']) as String? ?? '',
      pending: (j['pending'] as num?)?.toInt() ?? 0,
      tools: [for (final t in (j['tools'] as List? ?? const [])) '$t'],
      tmux: config is Map && config['tmux'] == true,
      hindsightServer: hindsight['server'] as String? ?? '',
      hindsightBank: hindsight['bank'] as String? ?? '',
      hindsightWired: [for (final t in (hindsight['wired'] as List? ?? const [])) '$t'],
    );
  }
}

/// How long ago [t] was, shortly: "just now", "2 min ago", "3 h ago".
String ago(DateTime t, {DateTime? now}) {
  final d = (now ?? DateTime.now()).difference(t);
  if (d.inMinutes < 1) return 'just now';
  if (d.inHours < 1) return '${d.inMinutes} min ago';
  if (d.inDays < 1) return '${d.inHours} h ago';
  return '${d.inDays} d ago';
}

/// A Claude session, on this or another computer, that can be continued.
class ClaudeSession {
  const ClaudeSession({
    required this.id,
    required this.machine,
    required this.cwd,
    required this.title,
    required this.branch,
    required this.updated,
  });

  final String id;

  /// The computer it last ran on.
  final String machine;

  /// Its folder, with the home folder written "~".
  final String cwd;
  final String title;
  final String branch;
  final DateTime? updated;

  factory ClaudeSession.fromJson(Map<String, dynamic> j) => ClaudeSession(
    id: j['id'] as String? ?? '',
    machine: j['machine'] as String? ?? '',
    cwd: j['cwd'] as String? ?? '',
    title: j['title'] as String? ?? '',
    branch: j['branch'] as String? ?? '',
    updated: _time(j['updated']),
  );
}

DateTime? _time(Object? seconds) =>
    seconds is num && seconds > 0 ? DateTime.fromMillisecondsSinceEpoch(seconds.toInt() * 1000) : null;

/// What the phone asks the computer's agent to do, over the SSH connection
/// that is already open. Every call is one command whose answer is JSON.
class CompanionAgent {
  CompanionAgent(this._run, {this.script, this.writeSecret});

  final RemoteRun _run;

  /// The agent program, needed only by [install].
  final String? script;

  /// Writes password answers as a file; without it they go through the
  /// agent's command line.
  final SecretWriter? writeSecret;

  /// The inbox, relative to the home folder.
  static const inbox = '.local/state/multiplex/inbox';

  /// Where the agent lives on the computer.
  static const home = r'"$HOME/.local/share/multiplex"';
  static const program = r'"$HOME/.local/share/multiplex/multiplex-agent"';

  /// The asset the app carries the agent in.
  static const asset = 'companion/agent/multiplex_agent.py';

  /// The sync key's place on each computer.
  static const keyPath = r'$HOME/.config/multiplex/hub_key';

  /// Single-quotes [text] for a POSIX shell.
  static String quote(String text) => "'${text.replaceAll("'", r"'\''")}'";

  /// [text] as a shell word that decodes back to it, for anything that
  /// would be awkward to quote (JSON, passwords, keys).
  static String _base64Pipe(String text) => 'printf %s ${base64.encode(utf8.encode(text))} | base64 -d';

  /// Input larger than this goes as a file when it can: one shell word
  /// (the whole command, for `sh -c`) may not exceed 128 KB on Linux.
  static const _bigInput = 64 * 1024;

  Future<Map<String, dynamic>> _call(String args, {String? input, bool allowFailure = false}) async {
    var command = input == null ? '$program $args' : '${_base64Pipe(input)} | $program $args';
    final write = writeSecret;
    if (input != null && write != null && input.length > _bigInput ~/ 4) {
      final bytes = utf8.encode(input).length;
      if (bytes > _bigInput) {
        final file = '.local/state/multiplex/input-${DateTime.now().microsecondsSinceEpoch}';
        await _run('umask 077 && mkdir -p "\$HOME/.local/state/multiplex"');
        await write(file, input);
        command = '$program $args < "\$HOME/$file"; rm -f "\$HOME/$file"';
      }
    }
    final ExecOutput result;
    try {
      result = await _run(command);
    } catch (e) {
      throw AgentError('$e');
    }
    final line = result.stdout.trim().split('\n').lastWhere((l) => l.startsWith('{'), orElse: () => '');
    if (line.isEmpty) {
      final why = result.stderr.trim();
      if (result.exitCode == 127 || why.contains('No such file')) {
        throw const AgentError('AI is not set up on this computer.');
      }
      throw AgentError(why.isEmpty ? 'The AI helper on the computer did not answer.' : why);
    }
    final Map<String, dynamic> json;
    try {
      json = (jsonDecode(line) as Map).cast<String, dynamic>();
    } on FormatException {
      throw const AgentError('The AI helper on the computer answered with something unreadable.');
    }
    if (!allowFailure && json['ok'] == false) throw AgentError(json['error'] as String? ?? 'Failed');
    return json;
  }

  /// Copies the agent to the computer (compressed, in one command) and
  /// checks it runs. Needs Python 3 there.
  Future<String> install() async {
    final script = this.script;
    if (script == null) throw StateError('No agent script to install');
    final payload = base64.encode(gzip.encode(utf8.encode(script)));
    final tmp = '$home/.multiplex-agent.new';
    final command = [
      'command -v python3 >/dev/null || { echo "Python 3 is needed on this computer" >&2; exit 3; }',
      'mkdir -p $home',
      'printf %s $payload | base64 -d | gzip -dc > $tmp',
      'chmod 755 $tmp',
      'mv -f $tmp $program',
      '$program version',
    ].join(' && ');
    final result = await _run(command);
    if (result.exitCode != 0 && result.exitCode != null) {
      final why = result.stderr.trim();
      throw AgentError(why.isEmpty ? 'Setting up AI failed (exit ${result.exitCode})' : why);
    }
    final version = (jsonDecode(result.stdout.trim().split('\n').last) as Map)['version'];
    return '$version';
  }

  /// Saves the private sync key on the computer, readable only by the user.
  Future<void> storeKey(String privatePem) async {
    final pem = privatePem.endsWith('\n') ? privatePem : '$privatePem\n';
    final write = writeSecret;
    final dir = r'"$HOME/.config/multiplex"';
    final result = await _run(
      write != null
          ? 'umask 077 && mkdir -p $dir && chmod 700 $dir'
          : 'umask 077 && mkdir -p $dir && ${_base64Pipe(pem)} > "$keyPath"',
    );
    if (result.exitCode != null && result.exitCode != 0) throw AgentError(result.stderr.trim());
    if (write != null) await write('.config/multiplex/hub_key', pem);
  }

  /// Puts [text] on the computer's clipboard. It may be private, so with a
  /// [writeSecret] it goes as a file rather than on the command line.
  Future<void> setClipboard(String text) async {
    final write = writeSecret;
    if (write == null) {
      await desktop('clipboard-set', null, text);
      return;
    }
    await _run('umask 077 && mkdir -p "\$HOME/$inbox"');
    await write('$inbox/clipboard.in', text);
    await desktop('clipboard-set', '@file');
  }

  /// Writes the agent's settings and the AI tools' hooks, and syncs the
  /// sessions once.
  Future<Map<String, dynamic>> setup({
    required String machine,
    required CompanionSettings settings,
    required String? remote,
    required bool hasKey,
    required bool root,
  }) {
    final args = [
      'setup',
      '--machine ${quote(machine)}',
      '--remote ${quote(remote ?? '')}',
      '--key ${hasKey ? '"$keyPath"' : "''"}',
      '--sync ${settings.syncSessions && remote != null ? 'on' : 'off'}',
      '--sessions ${settings.syncSessions ? 'on' : 'off'}',
      '--relay ${settings.relay.name}',
      '--root ${root ? 'on' : 'off'}',
    ];
    return _call(args.join(' '), allowFailure: true);
  }

  /// Lets sudo on this computer skip its fingerprint reader while the phone
  /// can approve, by adding one rule to sudo's settings. That needs root:
  /// [password] goes as a private file, never on a command line, so
  /// without [writeSecret] nothing is done. Returns whether the rule is in.
  Future<bool> enableRootRule(String password) async {
    final write = writeSecret;
    if (write == null) return false;
    await _run('umask 077 && mkdir -p "\$HOME/.local/state/multiplex"');
    await write('.local/state/multiplex/root.in', password);
    final result = await _call('root-pam enable', allowFailure: true);
    return result['root_pam'] == true;
  }

  /// Takes the AI tools' hooks out again; sessions stay in the hub.
  Future<void> uninstall() => _call('uninstall');

  Future<AgentStatus> status() async => AgentStatus.fromJson(await _call('status'));

  /// Brings in other computers' sessions and shares this one's.
  Future<Map<String, dynamic>> sync() => _call('sync');

  /// Prepares the hub on the server that keeps it, letting [publicKey] in
  /// for git only.
  Future<void> hubInit(String path, String publicKey) =>
      _call('hub-init --path ${quote(path)} --pubkey ${quote(publicKey)}');

  /// Waits up to [timeout] for Claude's questions to differ from [known]
  /// (the ids already shown), or for a notice. While the phone keeps calling
  /// this, the computer sends questions here.
  Future<InboxBatch> waitInbox({Set<String> known = const {}, Duration timeout = const Duration(seconds: 25)}) async {
    final ids = known.isEmpty ? '' : ' --known ${quote(known.join(','))}';
    return InboxBatch.fromJson(await _call('inbox wait --timeout ${timeout.inSeconds}$ids'));
  }

  /// Sends the phone's answer to a waiting question.
  Future<void> answer(String requestId, Map<String, dynamic> answer) async {
    final write = writeSecret;
    if (write != null && answer.containsKey('password')) {
      if (!RegExp(r'^[0-9a-f]{6,32}$').hasMatch(requestId)) throw const AgentError('bad id');
      await write('$inbox/$requestId.answer', jsonEncode(answer));
      return;
    }
    await _call('inbox answer ${quote(requestId)}', input: jsonEncode(answer));
  }

  Future<List<ClaudeSession>> sessions({int limit = 40}) async {
    final json = await _call('sessions list --limit $limit');
    return [
      for (final s in (json['sessions'] as List? ?? const []))
        if (s is Map) ClaudeSession.fromJson(s.cast<String, dynamic>()),
    ];
  }

  /// Gets a session ready on this computer; returns the command that
  /// continues it.
  Future<String> prepareSession(String id) async {
    final json = await _call('sessions prepare ${quote(id)}');
    return json['command'] as String;
  }

  /// Which Hindsight server and bank this computer's AI tools use, and
  /// which tools are wired. With [offline], the server is not asked.
  Future<HindsightHostStatus> hindsightStatus({bool offline = false}) async =>
      HindsightHostStatus.fromJson(await _call('hindsight status${offline ? ' --offline' : ''}'));

  /// Points every AI tool on this computer at the Hindsight server [url],
  /// bank [bank], with Hindsight's own installer. [apiKey] goes as a private
  /// file, never on a command line, so without [writeSecret] nothing is
  /// done. Takes a while: the installer comes from npm.
  Future<HindsightHostStatus> hindsightSetup({required String url, required String bank, required String apiKey}) async {
    final write = writeSecret;
    if (write == null) throw const AgentError('This connection cannot hand over the API key safely.');
    await _run('umask 077 && mkdir -p "\$HOME/.local/state/multiplex"');
    await write(hindsightKeyFile, apiKey);
    return HindsightHostStatus.fromJson(await _call('hindsight setup --url ${quote(url)} --bank ${quote(bank)}'));
  }

  /// Unwires Hindsight from this computer's AI tools; with [forget], its
  /// config (and key) goes too. The memory stays on the server.
  Future<HindsightHostStatus> hindsightOff({bool forget = false}) async =>
      HindsightHostStatus.fromJson(await _call('hindsight off${forget ? ' --forget' : ''}'));

  /// Where [hindsightSetup] leaves the key for the agent, relative to home.
  static const hindsightKeyFile = '.local/state/multiplex/hindsight.in';

  /// The AI tools the companion knows, and which it looks after here.
  Future<List<AiTool>> tools() async => AiTool.listFrom(await _call('tools'));

  /// Turns the companion on or off for one AI tool here.
  Future<List<AiTool>> setTool(String id, bool on) async =>
      AiTool.listFrom(await _call('tools --${on ? 'enable' : 'disable'} ${quote(id)}'));

  /// Whether AI tools start inside tmux here.
  Future<TmuxState> tmux() async => TmuxState.fromJson(await _call('tmux'));

  Future<TmuxState> setTmux(bool on) async => TmuxState.fromJson(await _call('tmux --${on ? 'on' : 'off'}'));

  /// The AI sessions running in tmux here, newest first.
  Future<List<RunningAi>> live() async {
    final json = await _call('live');
    return [
      for (final s in (json['sessions'] as List? ?? const []))
        if (s is Map) RunningAi.fromJson(s.cast<String, dynamic>()),
    ];
  }

  /// Types [text] into the running AI [key], if it is still at [turn] (what
  /// the user saw). The text goes on stdin, never through the shell. Returns
  /// the next turn.
  Future<int> send(String key, int turn, String text) async {
    final json = await _call('send ${quote(key)} --turn $turn', input: text);
    return (json['turn'] as num?)?.toInt() ?? turn + 1;
  }

  /// The last [lines] lines of the running AI's terminal.
  Future<String> screen(String key, {int lines = 60}) async =>
      (await _call('screen ${quote(key)} --lines $lines'))['text'] as String? ?? '';

  /// One Omarchy desktop action; see the agent's `desktop` command.
  Future<Map<String, dynamic>> desktop(String action, [String? value, String? input]) =>
      _call('desktop ${quote(action)}${value == null ? '' : ' ${quote(value)}'}', input: input);
}
