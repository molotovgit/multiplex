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
import 'package:multiplex/ui/companion/finished_ai_screen.dart';
import 'package:multiplex/ui/companion/live_sessions_screen.dart';
import 'package:multiplex/ui/companion/shared_memory_screen.dart';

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
  String shared = '- Be brief.\n';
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
    if (args == 'shared get') return _out({'ok': true, 'text': shared});
    if (args == 'shared set') {
      shared = stdin[args]!;
      return _out({'ok': true, 'rev': 'abc'});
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
    setUp(() => store.updateCompanion(store.companion.withMachine('h1')));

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

    Future<_Pc> open(WidgetTester tester, String state) async {
      final pc = _Pc()..live = [_ai('mx-claude-1', state, reply: 'All 12 tests pass.')];
      await show(
        tester,
        LiveSessionScreen(
          agent: CompanionAgent(pc.run),
          ai: RunningAi.fromJson(pc.live.single),
          toolLabel: 'Claude Code',
        ),
      );
      return pc;
    }

    IconButton send(WidgetTester tester) => tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.arrow_upward));

    testWidgets('shows the terminal and last reply; Send waits until the AI does', (tester) async {
      final pc = await open(tester, 'working');
      expect(find.textContaining('claude> fix the tests'), findsOneWidget);
      expect(find.text('Last reply'), findsOneWidget);
      expect(pc.log, contains("screen 'mx-claude-1' --lines 60"));
      await tester.enterText(find.byType(TextField), 'next');
      await tester.pump();
      expect(send(tester).onPressed, isNull);
      expect(find.text('Answer it'), findsNothing);

      final reads = pc.count("screen 'mx-claude-1' --lines 60");
      pc.live = [_ai('mx-claude-1', 'waiting')];
      await tester.pump(const Duration(milliseconds: 1500));
      await tester.pumpAndSettle();
      expect(pc.count("screen 'mx-claude-1' --lines 60"), reads + 1);
      expect(send(tester).onPressed, isNotNull);
      await close(tester);
    });

    testWidgets('sends the text verbatim with the turn the user saw, then shows Working', (tester) async {
      final pc = await open(tester, 'waiting');
      await tester.enterText(find.byType(TextField), _nasty);
      await tester.pump();
      // Once the message is in, the computer says it is working.
      pc.live = [_ai('mx-claude-1', 'working', turn: 4)];
      await tester.tap(find.byTooltip('Send'));
      await tester.pumpAndSettle();
      expect(pc.log, contains("send 'mx-claude-1' --turn 3"));
      expect(pc.stdin["send 'mx-claude-1' --turn 3"], _nasty);
      expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, isEmpty);
      expect(find.text('Working'), findsOneWidget);
      expect(send(tester).onPressed, isNull);
      await close(tester);
    });

    testWidgets('a refused send says why and reads the AI again', (tester) async {
      final pc = await open(tester, 'waiting')
        ..sendReply = {'ok': false, 'error': 'The AI has moved on since you looked; check it again.'};
      final reads = pc.count('live');
      await tester.enterText(find.byType(TextField), 'go on');
      await tester.pump();
      await tester.tap(find.byTooltip('Send'));
      await tester.pumpAndSettle();
      expect(find.text('The AI has moved on since you looked; check it again.'), findsOneWidget);
      expect(pc.count('live'), greaterThan(reads));
      expect(find.text('go on'), findsOneWidget, reason: 'the message is kept to send again');
      await close(tester);
    });

    testWidgets('an AI that asks offers to answer it', (tester) async {
      await open(tester, 'asking');
      expect(find.text('Answer it'), findsOneWidget);
      expect(send(tester).onPressed, isNull);
      await close(tester);
    });
  });

  group('A tapped "finished" notification', () {
    const reply = 'Done. Two things:\n\n• Over USB: fine.\n• Through Multiplex: live.';
    const tapped = OpenAiAction(
      hostId: 'h1',
      sessionId: 's-mx-claude-1',
      agent: 'claude',
      cwd: '~/Work/app',
      title: 'app · Claude finished',
      reply: reply,
    );

    test('the tap carries which AI, and nothing without a session', () {
      final a = IncomingAction.parse({...{'type': 'ai', 'hostId': 'h1', 'sessionId': 's1', 'agent': 'codex', 'cwd': '~/x', 'title': 't', 'body': 'b'}});
      expect(a, isA<OpenAiAction>());
      final ai = a! as OpenAiAction;
      expect((ai.hostId, ai.sessionId, ai.agent, ai.cwd, ai.title, ai.reply), ('h1', 's1', 'codex', '~/x', 't', 'b'));
      expect(IncomingAction.parse({'type': 'ai', 'hostId': 'h1', 'sessionId': ''}), isNull);
      expect(IncomingAction.parse({'type': 'ai', 'sessionId': 's1'}), isNull);
    });

    Widget screen(_Pc pc) => FinishedAiScreen(
      host: host,
      action: tapped,
      connect: (_, h) async => LiveSession(id: 'c1', host: h, ssh: _Ssh()),
      agentFor: (_) => CompanionAgent(pc.run),
    );

    testWidgets('an AI still running in tmux opens on its own screen, with the message box', (tester) async {
      final pc = _Pc()..live = [_ai('mx-claude-1', 'waiting', reply: 'All 12 tests pass.')];
      await show(tester, screen(pc));
      expect(find.byType(LiveSessionScreen), findsOneWidget);
      expect(find.text('Claude Code'), findsOneWidget);
      expect(find.byTooltip('Send'), findsOneWidget);
      await close(tester);
    });

    testWidgets('one not running shows the whole reply and offers to continue it', (tester) async {
      final pc = _Pc()..live = [_ai('mx-codex-9', 'waiting', tool: 'codex')];
      await show(tester, screen(pc));
      expect(find.byType(LiveSessionScreen), findsNothing);
      expect(find.text('app · Claude finished'), findsOneWidget);
      expect(find.text('omarchy · ~/Work/app'), findsOneWidget);
      expect(find.text(reply), findsOneWidget);
      expect(find.text('Continue this session'), findsOneWidget);
      await close(tester);
    });

    testWidgets('with messages from the phone off there, it still offers to continue', (tester) async {
      final pc = _Pc();
      final agent = CompanionAgent((c) async => c.endsWith(' live') ? _out({'ok': false, 'error': 'tmux is off'}) : pc.run(c));
      await show(
        tester,
        FinishedAiScreen(host: host, action: tapped, connect: (_, h) async => LiveSession(id: 'c1', host: h, ssh: _Ssh()), agentFor: (_) => agent),
      );
      expect(find.text('Continue this session'), findsOneWidget);
      await close(tester);
    });

    testWidgets('a computer it cannot reach says so', (tester) async {
      await show(
        tester,
        FinishedAiScreen(host: host, action: tapped, connect: (_, _) async => null, agentFor: (_) => CompanionAgent(_Pc().run)),
      );
      expect(find.text('Could not reach omarchy.'), findsOneWidget);
      expect(find.text(reply), findsOneWidget);
      await close(tester);
    });
  });

  group('AI tab', () {
    setUp(() {
      store.saveHost(host);
      store.updateCompanion(store.companion.withMachine('h1'));
    });

    testWidgets('shared memory loads and saves through a connected computer', (tester) async {
      final pc = _Pc();
      companion.watch('s1', 'h1', CompanionAgent(pc.run));
      await show(tester, const SharedMemoryScreen());
      expect(find.text('- Be brief.\n'), findsOneWidget);
      expect(find.text('Through omarchy'), findsOneWidget);
      await tester.enterText(find.byType(TextField), _nasty);
      await tester.pump();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(pc.shared, _nasty);
      expect(find.text('Saved and synced'), findsOneWidget);
    });

    testWidgets('shared memory offers to connect when no computer is', (tester) async {
      store.saveHost(const Host(id: 'pc', label: 'desk', address: 'pc', username: 'me'));
      store.updateCompanion(store.companion.withMachine('pc'));
      await show(tester, const SharedMemoryScreen());
      expect(find.text('Connect to a computer'), findsOneWidget);
      expect(find.text('Connect to desk'), findsOneWidget);
      expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'Save')).onPressed, isNull);
      // Let the store's delayed save run.
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('shared memory shows the computer\'s refusal', (tester) async {
      final pc = _Pc();
      companion.watch(
        's1',
        'h1',
        CompanionAgent((c) {
          if (c.contains('shared set')) {
            return Future.value(_out({'ok': false, 'error': 'Memory sync is off on this computer.'}));
          }
          return pc.run(c);
        }),
      );
      await show(tester, const SharedMemoryScreen());
      await tester.enterText(find.byType(TextField), 'x');
      await tester.pump();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(find.text('Memory sync is off on this computer.'), findsOneWidget);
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
      await tester.tap(find.text('Sync all now'));
      await tester.pump();
      expect(find.text('No computer with AI is connected'), findsOneWidget);
      await tester.pump(const Duration(seconds: 10));
    });
  });
}
