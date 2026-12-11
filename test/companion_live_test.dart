import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:multiplex/app/app_scope.dart';
import 'package:multiplex/app/theme.dart';
import 'package:multiplex/companion/companion_agent.dart';
import 'package:multiplex/companion/companion_scope.dart';
import 'package:multiplex/companion/companion_service.dart';
import 'package:multiplex/companion/companion_settings.dart';
import 'package:multiplex/companion/hindsight.dart';
import 'package:multiplex/companion/live_sessions.dart';
import 'package:multiplex/data/models.dart';
import 'package:multiplex/data/vault_backend.dart';
import 'package:multiplex/data/vault_store.dart';
import 'package:multiplex/platform/incoming_actions.dart';
import 'package:multiplex/sessions/session_manager.dart';
import 'package:multiplex/src/rust/api/ssh_types.dart';
import 'package:multiplex/src/rust/api/ssh.dart';
import 'package:multiplex/ui/companion/ai_home_screen.dart';
import 'package:multiplex/ui/companion/companion_panel.dart';
import 'package:multiplex/ui/companion/ai_terminal.dart';
import 'package:multiplex/ui/companion/live_sessions_screen.dart';
import 'package:multiplex/ui/companion/hindsight_memory_screen.dart';

ExecOutput _out(Object json) => ExecOutput(stdout: jsonEncode(json), stderr: '', exitCode: 0, truncated: false);

int _secondsAgo(int s) => DateTime.now().millisecondsSinceEpoch ~/ 1000 - s;

/// A message that would do harm if a shell ever read it.
const _nasty = 'it\'s "done"? \$(rm -rf ~) `reboot` \$HOME\nline two\\n; echo pwned | sh\n';

/// A companion computer: answers the agent's commands from its fields and
/// logs each one (without the agent's path).
class _Pc {
  _Pc({this.name = 'omarchy'});

  final String name;
  final log = <String>[];
  final stdin = <String, String>{};

  Map<String, dynamic> status = {
    'ok': true,
    'version': '1.0.0',
    'machine': 'omarchy',
    'hooks': true,
    'claude': true,
    'omarchy': false,
    'last_sync': _secondsAgo(120),
    'last_sync_error': null,
    'tools': ['claude'],
    'config': {'tmux': false},
    'pending': 0,
  };
  final tools = [
    {'id': 'claude', 'label': 'Claude Code', 'installed': true, 'enabled': true, 'memory': true, 'relay': true},
    {'id': 'codex', 'label': 'Codex', 'installed': true, 'enabled': false, 'memory': true, 'relay': true},
    {'id': 'gemini', 'label': 'Gemini CLI', 'installed': false, 'enabled': false},
  ];
  Map<String, dynamic> tmux = {'ok': true, 'tmux': true, 'tmux_missing': false, 'rc_files': <String>[]};
  List<Map<String, dynamic>> live = [];
  Object sendReply = {'ok': true, 'turn': 4};
  Object syncReply = {'ok': true};
  Map<String, dynamic> hindsight = {
    'ok': true,
    'configured': false,
    'server': '',
    'bank': '',
    'token': false,
    'tools': [
      {'id': 'claude', 'label': 'Claude Code', 'installed': true, 'supported': true, 'wired': false},
      {'id': 'codex', 'label': 'Codex', 'installed': true, 'supported': true, 'wired': false},
      {'id': 'gemini', 'label': 'Gemini CLI', 'installed': false, 'supported': false, 'wired': false},
    ],
    'wired': <String>[],
  };
  String screen = 'claude> fix the tests\n\nAll 12 tests pass.\n';

  static final _program = CompanionAgent.program;

  Future<ExecOutput> run(String command) async {
    if (command.contains('inbox wait')) return Completer<ExecOutput>().future;
    final args = command.substring(command.indexOf(_program) + _program.length + 1);
    log.add(args);
    final input = RegExp(r'^printf %s (\S+) \| base64 -d \| ').firstMatch(command)?.group(1);
    if (input != null) stdin[args] = utf8.decode(base64.decode(input));
    if (args == 'status') return _out(status);
    if (args.startsWith('tools')) {
      for (final m in RegExp(r"--(enable|disable) '(\w+)'").allMatches(args)) {
        tools.firstWhere((t) => t['id'] == m.group(2))['enabled'] = m.group(1) == 'enable';
      }
      return _out({'ok': true, 'tools': tools});
    }
    if (args.startsWith('tmux')) {
      if (args.endsWith('--on')) tmux['tmux'] = true;
      if (args.endsWith('--off')) tmux['tmux'] = false;
      return _out(tmux);
    }
    if (args == 'live') return _out({'ok': true, 'sessions': live});
    if (args.startsWith('send ')) return _out(sendReply);
    if (args.startsWith('screen ')) return _out({'ok': true, 'text': screen});
    if (args.startsWith('hindsight status')) return _out(hindsight);
    if (args.startsWith('hindsight setup')) {
      final url = RegExp(r"--url '([^']*)'").firstMatch(args)!.group(1)!;
      final bank = RegExp(r"--bank '([^']*)'").firstMatch(args)!.group(1)!;
      final tools = [
        for (final t in hindsight['tools'] as List) {...(t as Map<String, dynamic>), 'wired': t['installed'] == true && t['supported'] == true},
      ];
      hindsight = {...hindsight, 'configured': true, 'server': url, 'bank': bank, 'token': true, 'tools': tools, 'wired': ['claude', 'codex']};
      return _out(hindsight);
    }
    if (args == 'sync') return _out(syncReply);
    return _out({'ok': true});
  }

  int count(String args) => log.where((c) => c == args).length;
}

Map<String, dynamic> _ai(String key, String state, {int turn = 3, String reply = '', String tool = 'claude'}) => {
  'key': key,
  'tool': tool,
  'session_id': 's-$key',
  'cwd': '~/Work/app',
  'state': state,
  'turn': turn,
  'updated': _secondsAgo(5),
  'last_reply': reply,
  'attach': 'tmux -L multiplex attach -t $key',
};

class _Ssh implements SshSession {
  @override
  bool isConnected() => true;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  late VaultStore store;
  late SessionManager sessions;
  late CompanionService companion;
  const host = Host(id: 'h1', label: 'omarchy', address: '10.0.0.2');

  setUp(() async {
    store = await VaultStore.open(MemoryBackend());
    sessions = SessionManager(store);
    companion = CompanionService(store, sessions, notify: (_) async {}, pollGap: Duration.zero);
  });

  tearDown(() => companion.dispose());

  Future<void> show(WidgetTester tester, Widget home) async {
    tester.view.physicalSize = const Size(420, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      AppScope(
        vault: store,
        manager: sessions,
        child: MaterialApp(
          theme: AppTheme.build(store.activeTheme),
          home: home,
          builder: (context, child) => CompanionScope(service: companion, child: child!),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// Takes the tree down, so polling screens stop their timers.
  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  }

  Widget panel(_Pc pc) => Scaffold(
    body: CompanionPanel(
      host: host,
      agent: CompanionAgent(pc.run),
      enroll: () async => {'ok': true},
      remove: () async {},
      continueWork: (_) {},
    ),
  );

  group('Agent', () {
    test('status reads last sync, its error, the tools and tmux', () {
      final s = AgentStatus.fromJson({
        'last_sync': null,
        'last_sync_error': 'hub unreachable',
        'last_error': 'old',
        'tools': ['claude', 'codex'],
        'config': {'tmux': true},
      });
      expect(s.lastSync, isNull);
      expect(s.syncLabel(), 'Never synced');
      expect(s.lastError, 'hub unreachable');
      expect(s.tools, ['claude', 'codex']);
      expect(s.tmux, isTrue);
      final now = DateTime(2026, 1, 1, 12);
      final synced = AgentStatus.fromJson({'last_sync': now.millisecondsSinceEpoch ~/ 1000 - 7200});
      expect(synced.syncLabel(now: now), 'Synced 2 h ago');
      expect(synced.lastError, '');
    });

    test('a running AI parses, with an empty reply for null', () {
      final ai = RunningAi.fromJson({..._ai('mx-claude-1', 'asking'), 'last_reply': null});
      expect(ai.state, RunningState.asking);
      expect(ai.turn, 3);
      expect(ai.lastReply, '');
      expect(ai.updated, isNotNull);
      expect(RunningState.parse('nonsense'), RunningState.working);
    });

    test('send: the message goes on stdin, encoded, and arrives verbatim through a real shell', () async {
      String? command;
      final agent = CompanionAgent((c) async {
        command = c;
        return _out({'ok': true, 'turn': 4});
      });
      expect(await agent.send('mx-claude-1', 3, _nasty), 4);
      final b64 = base64.encode(utf8.encode(_nasty));
      expect(command, 'printf %s $b64 | base64 -d | ${CompanionAgent.program} send \'mx-claude-1\' --turn 3');

      // The same command, with the agent swapped for cat, hands the text over
      // byte for byte, and nothing in it runs.
      final shell = await Process.run('sh', [
        '-c',
        '${command!.substring(0, command!.indexOf(CompanionAgent.program))}cat',
      ]);
      expect(shell.exitCode, 0);
      expect(shell.stdout, _nasty);
    });

    test('a key is quoted, so it cannot break out either', () async {
      String? command;
      final agent = CompanionAgent((c) async {
        command = c;
        return _out({'ok': true, 'text': ''});
      });
      await agent.screen("x'; reboot; '", lines: 80);
      expect(command, endsWith("screen 'x'\\''; reboot; '\\''' --lines 80"));
    });

    test('a refused send is an error with the computer\'s words', () async {
      final agent = CompanionAgent((c) async => _out({'ok': false, 'error': 'The AI has moved on'}));
      await expectLater(
        agent.send('k', 1, 'hi'),
        throwsA(isA<AgentError>().having((e) => e.message, 'message', 'The AI has moved on')),
      );
    });
  });

  group('Computer page', () {
    setUp(
      () => store.updateCompanion(
        store.companion.withMachine('h1').copyWith(hub: SessionsHub.github, repository: 'me/ai-sessions'),
      ),
    );

    testWidgets('its AI tools join the Hindsight memory; the key goes as a private file', (tester) async {
      store.updateCompanion(
        store.companion.copyWith(hindsightUrl: 'http://hs:8888', hindsightKey: 'hs-secret-key', hindsightBank: 'amir'),
      );
      final pc = _Pc();
      final secrets = <String, String>{};
      final commands = <String>[];
      await show(
        tester,
        Scaffold(
          body: CompanionPanel(
            host: host,
            agent: CompanionAgent(
              (c) {
                commands.add(c);
                return pc.run(c);
              },
              writeSecret: (path, text) async => secrets[path] = text,
            ),
            enroll: () async => {'ok': true},
            remove: () async {},
            continueWork: (_) {},
          ),
        ),
      );
      expect(find.text('Not using the memory yet'), findsOneWidget);
      await tester.tap(find.text('Use Hindsight'));
      await tester.pumpAndSettle();
      expect(secrets, {CompanionAgent.hindsightKeyFile: 'hs-secret-key'});
      expect(commands.where((c) => c.contains('hindsight setup')).single, contains("hindsight setup --url 'http://hs:8888' --bank 'amir'"));
      expect(commands.any((c) => c.contains('hs-secret-key')), isFalse, reason: 'never on a command line');
      expect(find.text('Claude Code and Codex share the memory · bank amir'), findsOneWidget);
      expect(store.companion.hindsightMachines, ['h1']);
      await tester.pump(const Duration(seconds: 10));
    });

    testWidgets('shows when it last synced, never, or why not', (tester) async {
      final pc = _Pc();
      await show(tester, panel(pc));
      expect(find.text('Synced 2 min ago'), findsOneWidget);
      expect(companion.statuses['h1']?.lastSync, isNotNull, reason: 'the AI tab learns it too');

      await close(tester);
      pc.status = {...pc.status, 'last_sync': null, 'last_sync_error': 'Could not reach the hub'};
      await show(tester, panel(pc));
      expect(find.text('Never synced'), findsOneWidget);
      expect(find.text('Could not reach the hub'), findsOneWidget);
    });

    testWidgets('AI tools: installed ones get switches that turn them on and off', (tester) async {
      final pc = _Pc();
      await show(tester, panel(pc));
      expect(find.text('Claude Code'), findsOneWidget);
      expect(find.text('Codex'), findsOneWidget);
      expect(find.text('Gemini CLI'), findsNothing, reason: 'not installed and off');

      await tester.tap(find.text('Codex'));
      await tester.pumpAndSettle();
      expect(pc.log, contains("tools --enable 'codex'"));
      expect(tester.widget<SwitchListTile>(find.widgetWithText(SwitchListTile, 'Codex')).value, isTrue);

      await tester.tap(find.text('Claude Code'));
      await tester.pumpAndSettle();
      expect(pc.log, contains("tools --disable 'claude'"));
      expect(tester.widget<SwitchListTile>(find.widgetWithText(SwitchListTile, 'Claude Code')).value, isFalse);
    });

    testWidgets('tmux: the switch turns it on; without tmux it says to install it', (tester) async {
      final pc = _Pc()..tmux = {'ok': true, 'tmux': false, 'tmux_missing': false, 'rc_files': <String>[]};
      await show(tester, panel(pc));
      final tile = find.widgetWithText(SwitchListTile, 'Let the phone message my AIs');
      expect(find.textContaining('Starts Claude Code inside tmux'), findsOneWidget);
      expect(find.text('Install tmux on this computer first'), findsNothing);
      await tester.tap(tile);
      await tester.pumpAndSettle();
      expect(pc.log, contains('tmux --on'));
      expect(tester.widget<SwitchListTile>(tile).value, isTrue);
      await close(tester);

      final bare = _Pc()..tmux = {'ok': true, 'tmux': false, 'tmux_missing': true, 'rc_files': <String>[]};
      await show(tester, panel(bare));
      expect(find.text('Install tmux on this computer first'), findsOneWidget);
      expect(tester.widget<SwitchListTile>(tile).onChanged, isNull);
    });

    testWidgets('"Running AIs" opens the list', (tester) async {
      final pc = _Pc()..live = [_ai('mx-claude-1', 'waiting')];
      await show(tester, panel(pc));
      await tester.tap(find.text('Running AIs'));
      await tester.pumpAndSettle();
      expect(find.text('On omarchy'), findsOneWidget);
      expect(find.text('Waiting for you'), findsOneWidget);
      await close(tester);
    });
  });

  group('Running AIs', () {
    testWidgets('lists each with its tool, folder, state and last reply, and keeps asking', (tester) async {
      final pc = _Pc()
        ..live = [
          _ai('mx-claude-1', 'working'),
          _ai('mx-codex-1', 'waiting', tool: 'codex', reply: 'Renamed the helper and updated 3 callers.'),
          _ai('mx-claude-2', 'asking'),
        ];
      await show(tester, LiveSessionsScreen(agent: CompanionAgent(pc.run), machineName: 'omarchy'));
      expect(find.text('Working'), findsOneWidget);
      expect(find.text('Waiting for you'), findsOneWidget);
      expect(find.text('Asking'), findsOneWidget);
      expect(find.text('Codex'), findsOneWidget);
      expect(find.text('Claude Code'), findsNWidgets(2));
      expect(find.text('Renamed the helper and updated 3 callers.'), findsOneWidget);
      expect(find.text('~/Work/app'), findsNWidgets(3));

      final asked = pc.count('live');
      pc.live = [_ai('mx-claude-1', 'waiting')];
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(pc.count('live'), asked + 1);
      expect(find.text('Waiting for you'), findsOneWidget);
      expect(find.text('Codex'), findsNothing);
      await close(tester);
    });

    testWidgets('with tmux off, explains and turns it on', (tester) async {
      final pc = _Pc()..tmux = {'ok': true, 'tmux': false, 'tmux_missing': false, 'rc_files': <String>[]};
      await show(tester, LiveSessionsScreen(agent: CompanionAgent(pc.run), machineName: 'omarchy'));
      expect(find.text('The phone cannot message your AIs yet'), findsOneWidget);
      await tester.tap(find.text('Turn it on'));
      await tester.pumpAndSettle();
      expect(pc.log, contains('tmux --on'));
      expect(find.text('No AI is running'), findsOneWidget);
      await close(tester);
    });

    testWidgets('with nothing running, offers a terminal on the computer', (tester) async {
      final pc = _Pc();
      await show(
        tester,
        LiveSessionsScreen(agent: CompanionAgent(pc.run), machineName: 'omarchy', host: const Host(id: 'pc', label: 'omarchy', address: 'pc')),
      );
      expect(find.text('No AI is running'), findsOneWidget);
      expect(find.text('Open a terminal'), findsOneWidget);
      await close(tester);
    });

    testWidgets('each is named after its session, and a new one after its tool', (tester) async {
      final pc = _Pc()
        ..live = [
          {..._ai('mx-claude-1', 'working'), 'title': 'add dark mode to the settings'},
          _ai('mx-claude-2', 'waiting'),
        ];
      await show(tester, LiveSessionsScreen(agent: CompanionAgent(pc.run), machineName: 'omarchy'));
      expect(find.text('add dark mode to the settings'), findsOneWidget);
      expect(find.text('Claude Code'), findsNWidgets(2), reason: 'under the name, and as the name of the untitled one');
      await close(tester);
    });

    testWidgets('tapping an AI opens it in a terminal, not a screen of its own', (tester) async {
      final pc = _Pc()..live = [_ai('mx-claude-1', 'waiting', reply: 'All 12 tests pass.')];
      final opened = <String>[];
      await show(
        tester,
        LiveSessionsScreen(
          agent: CompanionAgent(pc.run),
          machineName: 'omarchy',
          onOpen: (ai) async => opened.add(AiTerminal.attachCommand(ai)),
        ),
      );
      await tester.tap(find.text('All 12 tests pass.'));
      await tester.pumpAndSettle();
      expect(opened, ['tmux -L multiplex attach -t mx-claude-1']);
      await close(tester);
    });

    test("an AI without the computer's attach command gets the usual one, quoted", () {
      final ai = RunningAi.fromJson({..._ai("mx-claude-1'x", 'waiting'), 'attach': ''});
      expect(AiTerminal.attachCommand(ai), "tmux -L multiplex attach -t '=mx-claude-1'\\''x'");
    });
  });

  group('A tapped "finished" notification', () {
    const tapped = OpenAiAction(
      hostId: 'h1',
      sessionId: 's-mx-claude-1',
      agent: 'claude',
      cwd: '~/Work/app',
      title: 'app · Claude finished',
      reply: 'Done.',
    );

    test('the tap carries which AI, and nothing without a session', () {
      final a = IncomingAction.parse({'type': 'ai', 'hostId': 'h1', 'sessionId': 's1', 'agent': 'codex', 'cwd': '~/x', 'title': 't', 'body': 'b'});
      expect(a, isA<OpenAiAction>());
      final ai = a! as OpenAiAction;
      expect((ai.hostId, ai.sessionId, ai.agent, ai.cwd, ai.title, ai.reply), ('h1', 's1', 'codex', '~/x', 't', 'b'));
      expect(IncomingAction.parse({'type': 'ai', 'hostId': 'h1', 'sessionId': ''}), isNull);
      expect(IncomingAction.parse({'type': 'ai', 'sessionId': 's1'}), isNull);
    });

    /// Taps the notification with [agent] on the computer; returns what ran in the terminal.
    Future<List<String>> tap(WidgetTester tester, CompanionAgent agent, {bool reachable = true}) async {
      final ran = <String>[];
      await show(
        tester,
        Scaffold(
          body: Builder(
            builder: (context) => TextButton(
            onPressed: () => AiTerminal.openFinished(
              context,
              host,
              tapped,
              connect: (_, h) async => reachable ? LiveSession(id: 'c1', host: h, ssh: _Ssh()) : null,
              agentFor: (_) => agent,
              runner: (_, _, command) async => ran.add(command),
            ),
              child: const Text('tap'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('tap'));
      await tester.pumpAndSettle();
      return ran;
    }

    testWidgets('an AI still running in tmux is attached in a terminal', (tester) async {
      final pc = _Pc()..live = [_ai('mx-claude-1', 'waiting')];
      expect(await tap(tester, CompanionAgent(pc.run)), ['tmux -L multiplex attach -t mx-claude-1']);
      expect(find.byType(AlertDialog), findsNothing, reason: 'the "opening" dialog is gone');
    });

    testWidgets('one that stopped is continued in a terminal', (tester) async {
      final pc = _Pc()..live = [_ai('mx-codex-9', 'waiting', tool: 'codex')];
      final agent = CompanionAgent((c) async => c.contains('sessions prepare') ? _out({'ok': true, 'command': "cd ~/Work/app && claude --resume 's-mx-claude-1'"}) : pc.run(c));
      expect(await tap(tester, agent), ["cd ~/Work/app && claude --resume 's-mx-claude-1'"]);
    });

    testWidgets('with messages from the phone off there, it is still continued', (tester) async {
      final pc = _Pc();
      final agent = CompanionAgent((c) async {
        if (c.endsWith(' live')) return _out({'ok': false, 'error': 'tmux is off'});
        if (c.contains('sessions prepare')) return _out({'ok': true, 'command': 'claude --resume x'});
        return pc.run(c);
      });
      expect(await tap(tester, agent), ['claude --resume x']);
    });

    testWidgets('a session the computer cannot continue says why', (tester) async {
      final agent = CompanionAgent((c) async {
        if (c.endsWith(' live')) return _out({'ok': true, 'sessions': <Object>[]});
        return _out({'ok': false, 'error': 'No such session.'});
      });
      expect(await tap(tester, agent), isEmpty);
      expect(find.textContaining('No such session.'), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);
    });

    testWidgets('a computer it cannot reach opens nothing', (tester) async {
      expect(await tap(tester, CompanionAgent(_Pc().run), reachable: false), isEmpty);
    });
  });

  group('AI tab', () {
    setUp(() {
      store.saveHost(host);
      store.updateCompanion(
        store.companion.withMachine('h1').copyWith(hub: SessionsHub.github, repository: 'me/ai-sessions'),
      );
    });

    testWidgets('"Sync all now" syncs every connected computer and sums up', (tester) async {
      final a = _Pc();
      final b = _Pc(name: 'laptop')..syncReply = {'ok': false, 'error': 'hub unreachable'};
      store.saveHost(const Host(id: 'h2', label: 'laptop', address: '10.0.0.3'));
      store.updateCompanion(store.companion.withMachine('h2'));
      companion.watch('s1', 'h1', CompanionAgent(a.run));
      companion.watch('s2', 'h2', CompanionAgent(b.run));
      await show(tester, const AiHomeScreen());
      expect(find.text('Connected · asks this phone · synced 2 min ago'), findsNWidgets(2));

      await tester.scrollUntilVisible(find.text('Sync all now'), 200);
      await tester.tap(find.text('Sync all now'));
      await tester.pumpAndSettle();
      expect(a.count('sync'), 1);
      expect(b.count('sync'), 1);
      expect(find.text('Synced 1 of 2 · laptop: hub unreachable'), findsOneWidget);
      await tester.pump(const Duration(seconds: 10));
      await tester.pumpAndSettle();

      b.syncReply = {'ok': true};
      await tester.tap(find.text('Sync all now'));
      await tester.pumpAndSettle();
      expect(find.text('Synced 2 computers'), findsOneWidget);
      await tester.pump(const Duration(seconds: 10));
    });

    testWidgets('"Sync all now" with nothing connected says so', (tester) async {
      await show(tester, const AiHomeScreen());
      await tester.scrollUntilVisible(find.text('Sync all now'), 200);
      await tester.tap(find.text('Sync all now'));
      await tester.pump();
      expect(find.text('No computer with AI is connected'), findsOneWidget);
      await tester.pump(const Duration(seconds: 10));
    });
  });

  group('Memory screen', () {
    late List<String> asked;

    HindsightClient client({Map<String, HindsightReply>? replies}) {
      asked = [];
      return HindsightClient(
        url: 'http://hs:8888/',
        apiKey: 'k',
        bank: 'amir',
        send: (method, uri, {token, body}) async {
          asked.add('$method ${uri.path}${uri.hasQuery ? '?${uri.query}' : ''}${body == null ? '' : ' ${jsonEncode(body)}'}');
          expect(token, 'k');
          final key = '$method ${uri.path}';
          if (replies != null && replies.containsKey(key)) return replies[key]!;
          if (key.endsWith('/memories/recall')) {
            return (status: 200, json: {'results': [{'id': 'm1', 'text': 'The staging server is staging.example.com', 'context': 'Claude Code memory note'}]});
          }
          if (key.endsWith('/memories/list')) {
            return (status: 200, json: {'items': [{'id': 'm2', 'text': 'Use pnpm in the web app', 'mentioned_at': DateTime.now().toUtc().toIso8601String()}], 'total': 1});
          }
          if (key.endsWith('/memories')) return (status: 200, json: {'success': true, 'operation_id': 'op1'});
          if (key.endsWith('/operations')) {
            final waiting = uri.queryParameters['status'] == 'pending';
            return (status: 200, json: {'operations': [if (waiting) {'id': 'op1', 'operation_type': 'retain', 'status': 'pending', 'created_at': DateTime.now().toUtc().toIso8601String()}]});
          }
          return (status: 404, json: null);
        },
      );
    }

    testWidgets('searches, browses, adds and shows what is pending', (tester) async {
      final c = client();
      await show(tester, HindsightMemoryScreen(client: c));
      await tester.enterText(find.byType(TextField), 'staging');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      expect(find.text('The staging server is staging.example.com'), findsOneWidget);
      expect(asked, contains('POST /v1/default/banks/amir/memories/recall {"query":"staging","budget":"mid","max_tokens":4096}'));

      await tester.tap(find.text('Recent'));
      await tester.pumpAndSettle();
      expect(find.text('Use pnpm in the web app'), findsOneWidget);
      expect(find.text('1 memories in "amir", newest first'), findsOneWidget);

      await tester.tap(find.text('Add'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, 'Deploys go out on Fridays');
      await tester.tap(find.text('Keep in memory'));
      await tester.pumpAndSettle();
      final retain = asked.firstWhere((a) => a.startsWith('POST /v1/default/banks/amir/memories {'));
      expect(retain, contains('"content":"Deploys go out on Fridays"'));
      expect(retain, contains('"async":true'));
      expect(find.text('retain'), findsOneWidget, reason: 'it moved on to Pending');
      await tester.pump(const Duration(seconds: 10));
    });

    testWidgets('a refused key is said plainly', (tester) async {
      final c = client(replies: {'GET /v1/default/banks/amir/memories/list': (status: 401, json: null)});
      await show(tester, HindsightMemoryScreen(client: c, initialTab: 1));
      expect(find.text('The Hindsight server refused the API key.'), findsOneWidget);
    });

    testWidgets('without a server it leads to the setup', (tester) async {
      await show(tester, const HindsightMemoryScreen());
      expect(find.text('Set up AI memory'), findsOneWidget);
    });
  });
}
