import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:multiplex/app/app_scope.dart';
import 'package:multiplex/app/theme.dart';
import 'package:multiplex/companion/companion_agent.dart';
import 'package:multiplex/companion/companion_scope.dart';
import 'package:multiplex/companion/companion_service.dart';
import 'package:multiplex/companion/companion_settings.dart';
import 'package:multiplex/companion/hindsight.dart';
import 'package:multiplex/data/vault_backend.dart';
import 'package:multiplex/data/vault_store.dart';
import 'package:multiplex/sessions/session_manager.dart';
import 'package:multiplex/src/rust/api/keys.dart';
import 'package:multiplex/src/rust/api/ssh_types.dart';
import 'package:multiplex/data/models.dart';
import 'package:multiplex/ui/companion/companion_layer.dart';
import 'package:multiplex/ui/companion/companion_panel.dart';
import 'package:multiplex/ui/companion/ai_home_screen.dart';
import 'package:multiplex/ui/hosts/host_editor_screen.dart';
import 'package:multiplex/ui/companion/continue_work_screen.dart';
import 'package:multiplex/ui/companion/inbox_sheet.dart';
import 'package:multiplex/ui/companion/hindsight_setup_screen.dart';
import 'package:multiplex/ui/companion/sessions_hub_screen.dart';
import 'package:multiplex/ui/companion/root_password_dialog.dart';
import 'package:multiplex/ui/keys/key_tools.dart';

import 'security/fakes.dart';

class _Keys implements KeyTools {
  int made = 0;

  @override
  Future<KeyPairInfo> generate(KeyKind kind, {required String comment, String? passphrase}) async {
    made++;
    return KeyPairInfo(
      privatePem: 'PRIVATE',
      publicOpenssh: 'ssh-ed25519 AAAAsync $comment',
      fingerprint: 'SHA256:sync',
      algorithm: 'ssh-ed25519',
      comment: comment,
      encrypted: false,
    );
  }

  @override
  Future<KeyPairInfo> inspect(String pem, {String? passphrase}) => throw UnimplementedError();

  @override
  bool isEncrypted(String pem) => false;
}

/// A computer whose inbox holds [requests] once; later polls never end,
/// so no timers are left behind.
class _Computer {
  _Computer(this.requests);

  final List<Map<String, dynamic>> requests;
  final answers = <String, Map<String, dynamic>>{};
  bool _given = false;

  Future<ExecOutput> run(String command) {
    if (command.contains('inbox wait')) {
      if (_given) return Completer<ExecOutput>().future;
      _given = true;
      return Future.value(_out({'requests': requests, 'notices': <Object>[]}));
    }
    final id = RegExp(r"inbox answer '(\w+)'").firstMatch(command)?.group(1);
    if (id != null) {
      final b64 = RegExp(r'printf %s (\S+) \| base64 -d').firstMatch(command)!.group(1)!;
      answers[id] = jsonDecode(utf8.decode(base64.decode(b64))) as Map<String, dynamic>;
    }
    return Future.value(_out({'ok': true}));
  }

  static ExecOutput _out(Object json) => ExecOutput(stdout: jsonEncode(json), stderr: '', exitCode: 0, truncated: false);
}

/// Counts how often the settings were handed to the computers.
class _Pushing extends CompanionService {
  _Pushing(super.store, super.sessions) : super(notify: (_) async {}, retryDelay: Duration.zero, pollGap: Duration.zero);

  int pushed = 0;

  @override
  Future<int> pushSettings() async {
    pushed++;
    return 0;
  }
}

void main() {
  late VaultStore store;
  late SessionManager sessions;
  late CompanionService companion;

  setUp(() async {
    store = await VaultStore.open(MemoryBackend());
    sessions = SessionManager(store);
    companion = CompanionService(store, sessions, notify: (_) async {}, retryDelay: Duration.zero, pollGap: Duration.zero);
  });

  tearDown(() => companion.dispose());

  Future<void> show(WidgetTester tester, Widget home) async {
    // A tall phone, so whole cards are laid out and tappable.
    tester.view.physicalSize = const Size(420, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final nav = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      AppScope(
        vault: store,
        manager: sessions,
        child: MaterialApp(
          navigatorKey: nav,
          theme: AppTheme.build(store.activeTheme),
          home: home,
          builder: (context, child) => CompanionScope(
            service: companion,
            child: InboxPill(navigatorKey: nav, child: child!),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  group('AI memory setup', () {
    HindsightSend server({int banksStatus = 200, List<String> banks = const ['amir']}) =>
        (method, uri, {token, body}) async => switch (uri.path) {
          '/health' => (status: 200, json: {'status': 'healthy'}),
          '/v1/default/banks' => (
            status: token == 'right-key' ? banksStatus : 401,
            json: {'banks': [for (final b in banks) {'bank_id': b}]},
          ),
          _ => (status: 404, json: null),
        };

    testWidgets('tests the server, then keeps URL, key and bank', (tester) async {
      await show(tester, HindsightSetupScreen(send: server()));
      await tester.enterText(find.byKey(const ValueKey('hindsight-url')), '100.103.245.57:8888/');
      await tester.enterText(find.byKey(const ValueKey('hindsight-key')), 'wrong-key');
      await tester.tap(find.text('Test connection'));
      await tester.pumpAndSettle();
      expect(find.text('The Hindsight server refused the API key.'), findsOneWidget);

      await tester.enterText(find.byKey(const ValueKey('hindsight-key')), 'right-key');
      await tester.tap(find.text('Test connection'));
      await tester.pumpAndSettle();
      expect(find.text('Connected. The bank "amir" is there.'), findsOneWidget);
      expect(tester.widget<TextField>(find.byKey(const ValueKey('hindsight-key'))).obscureText, isTrue);

      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      final saved = store.companion;
      expect((saved.hindsightUrl, saved.hindsightKey, saved.hindsightBank), ('http://100.103.245.57:8888', 'right-key', 'amir'));
      expect(saved.hasHindsight, isTrue);
      expect(saved.onboarded, isTrue);
      // Kept in the vault, so encrypted with everything else.
      expect(jsonEncode(saved.toJson()), contains('right-key'));
    });

    testWidgets('a new bank is fine; a bad address or bank is not saved', (tester) async {
      await show(tester, HindsightSetupScreen(send: server(banks: const [])));
      await tester.enterText(find.byKey(const ValueKey('hindsight-url')), 'not a url');
      await tester.enterText(find.byKey(const ValueKey('hindsight-key')), 'right-key');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Enter the server'), findsOneWidget);
      expect(store.companion.hasHindsight, isFalse);

      await tester.enterText(find.byKey(const ValueKey('hindsight-url')), 'http://hs:8888');
      await tester.enterText(find.byKey(const ValueKey('hindsight-bank')), '../x');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(find.textContaining('A bank name'), findsOneWidget);

      await tester.enterText(find.byKey(const ValueKey('hindsight-bank')), 'team');
      await tester.tap(find.text('Test connection'));
      await tester.pumpAndSettle();
      expect(find.textContaining('is new'), findsOneWidget);
      // Let the store's delayed save run.
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('first run: "Not now" lets the user in and does not ask again', (tester) async {
      await show(tester, const CompanionFirstRun(child: Scaffold(body: Text('home'))));
      expect(find.text('One memory for all your AIs'), findsOneWidget);
      await tester.tap(find.text('Not now'));
      await tester.pumpAndSettle();
      expect(find.text('home'), findsOneWidget);
      expect(store.companion.onboarded, isTrue);
      expect(store.companion.hasHindsight, isFalse);

      await show(tester, const CompanionFirstRun(child: Scaffold(body: Text('again'))));
      expect(find.text('One memory for all your AIs'), findsNothing);
    });
  });

  group('Sessions hub', () {
    testWidgets('GitHub: checks the repository, makes one key and saves the choice', (tester) async {
      final keys = _Keys();
      await show(tester, SessionsHubScreen(keys: keys));
      expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Done')).onPressed, isNull);

      await tester.enterText(find.byType(TextField).first, 'just-a-name');
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      expect(find.textContaining('owner/name'), findsWidgets);
      expect(keys.made, 0);

      await tester.enterText(find.byType(TextField).first, 'https://github.com/me/claude-memory');
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      expect(find.text('Add this deploy key on GitHub'), findsOneWidget);
      expect(find.text('ssh-ed25519 AAAAsync multiplex-sessions'), findsOneWidget);
      expect(keys.made, 1);
      expect(store.keys.single.name, 'AI sessions sync');

      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      final saved = store.companion;
      expect(saved.onboarded, isTrue);
      expect(saved.hub, SessionsHub.github);
      expect(saved.repository, 'me/claude-memory');
      expect(saved.syncKeyId, store.keys.single.id);
      expect(saved.remoteUrl(null), 'git@github.com:me/claude-memory.git');
    });

    testWidgets('computers set up before the backup are told where it is', (tester) async {
      final pushing = _Pushing(store, sessions);
      companion.dispose();
      companion = pushing;
      store.updateCompanion(store.companion.withMachine('h1'));
      await show(tester, SessionsHubScreen(keys: _Keys()));
      await tester.enterText(find.byType(TextField).first, 'me/claude-memory');
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Done'));
      await tester.pump();
      expect(pushing.pushed, 1);
      expect(find.text('Sessions backup is set. Your computers start syncing now.'), findsOneWidget);
      await tester.pumpAndSettle();
    });

    testWidgets('a server hub needs a saved server', (tester) async {
      await show(tester, SessionsHubScreen(keys: _Keys()));
      await tester.tap(find.text('Your server'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add an SSH server'));
      await tester.pumpAndSettle();
      expect(find.byType(HostEditorScreen), findsOneWidget);
    });

    testWidgets('a backup set up before can be closed with Done at once', (tester) async {
      store.updateCompanion(store.companion.copyWith(hub: SessionsHub.github, repository: 'me/claude-memory', syncKeyId: () => 'k'));
      await show(tester, SessionsHubScreen(keys: _Keys()));
      expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Done')).onPressed, isNotNull);
      await tester.enterText(find.byType(TextField).first, 'me/other');
      await tester.pump();
      expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Done')).onPressed, isNull);
      // Let the store's delayed save run.
      await tester.pump(const Duration(seconds: 1));
    });
  });

  group('Inbox', () {
    final question = {
      'id': 'q1aaaa',
      'kind': 'question',
      'machine': 'omarchy',
      'cwd': '~/Work/app',
      'created': 1,
      'questions': [
        {
          'question': 'Which database?',
          'header': 'DB',
          'multiSelect': false,
          'options': [
            {'label': 'Postgres', 'description': 'Server'},
            {'label': 'SQLite', 'description': 'File'},
          ],
        },
      ],
    };
    final permission = {'id': 'p1aaaa', 'kind': 'permission', 'machine': 'omarchy', 'created': 2, 'tool': 'Bash', 'detail': 'rm -rf build'};
    final sudo = {'id': 's1aaaa', 'kind': 'sudo', 'machine': 'omarchy', 'created': 3, 'command': 'pacman -Syu'};

    Future<_Computer> watch(WidgetTester tester, List<Map<String, dynamic>> requests) async {
      final pc = _Computer(requests);
      companion.watch('s', 'h1', CompanionAgent(pc.run));
      await tester.pumpAndSettle();
      return pc;
    }

    testWidgets('the pill counts questions without showing them, and opens the answers', (tester) async {
      await show(tester, const Scaffold(body: Text('home')));
      expect(find.textContaining('Your AI needs you'), findsNothing);
      await watch(tester, [question, permission]);
      expect(find.text('Your AI needs you · 2'), findsOneWidget);
      // In the title row, clear of the keyboard and the Add button at the bottom.
      expect(tester.getBottomLeft(find.text('Your AI needs you · 2')).dy, lessThan(kToolbarHeight));
      expect(find.text('Which database?'), findsNothing);
      await tester.tap(find.text('Your AI needs you · 2'));
      await tester.pumpAndSettle();
      expect(find.text('Which database?'), findsOneWidget);
      expect(find.text('Allow Bash?'), findsOneWidget);
    });

    testWidgets('a question is answered with a picked option or typed text', (tester) async {
      final pc = await watch(tester, [question]);
      await show(tester, InboxSheet(unlock: FakeUnlock()));
      final send = find.widgetWithText(FilledButton, 'Send');
      expect(tester.widget<FilledButton>(send).onPressed, isNull);
      await tester.tap(find.text('SQLite'));
      await tester.pumpAndSettle();
      await tester.tap(send);
      await tester.pumpAndSettle();
      expect(pc.answers['q1aaaa'], {
        'answers': {'Which database?': 'SQLite'},
      });
      expect(find.text('All answered'), findsOneWidget);
    });

    testWidgets('typed text wins over a picked option', (tester) async {
      final pc = await watch(tester, [question]);
      await show(tester, InboxSheet(unlock: FakeUnlock()));
      await tester.tap(find.text('Postgres'));
      await tester.enterText(find.byType(TextField), 'DuckDB please');
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Send'));
      await tester.pumpAndSettle();
      expect(pc.answers['q1aaaa'], {
        'answers': {'Which database?': 'DuckDB please'},
      });
    });

    testWidgets('allowing needs the fingerprint; denying sends the reason', (tester) async {
      final pc = await watch(tester, [permission]);
      final unlock = FakeUnlock(false);
      await show(tester, InboxSheet(unlock: unlock));
      await tester.tap(find.text('Allow'));
      await tester.pumpAndSettle();
      expect(unlock.reasons, ['Allow Bash']);
      expect(pc.answers, isEmpty);

      await tester.enterText(find.byType(TextField), 'use make clean');
      await tester.tap(find.text('Deny'));
      await tester.pumpAndSettle();
      expect(pc.answers['p1aaaa'], {'behavior': 'deny', 'message': 'use make clean'});
    });

    testWidgets('root: asks the password once, keeps it, and sends it after the fingerprint', (tester) async {
      final pc = await watch(tester, [sudo]);
      final unlock = FakeUnlock();
      await show(tester, InboxSheet(unlock: unlock));
      expect(find.text('pacman -Syu'), findsOneWidget);
      await tester.tap(find.text('Approve'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'rootpw');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(unlock.reasons, ['Run as root on omarchy']);
      expect(pc.answers['s1aaaa'], {'password': 'rootpw'});
      expect(companion.rootPassword('h1'), 'rootpw');
    });

    testWidgets('root with a saved password still needs the fingerprint', (tester) async {
      companion.saveRootPassword('h1', 'saved');
      final pc = await watch(tester, [sudo]);
      final unlock = FakeUnlock(false);
      await show(tester, InboxSheet(unlock: unlock));
      await tester.tap(find.text('Approve'));
      await tester.pumpAndSettle();
      expect(pc.answers, isEmpty);
      unlock.answer = true;
      await tester.tap(find.text('Approve'));
      await tester.pumpAndSettle();
      expect(pc.answers['s1aaaa'], {'password': 'saved'});
    });
  });

  group('Companion screen', () {
    const host = Host(id: 'h1', label: 'omarchy', address: '10.0.0.2');

    /// Answers like an Omarchy computer with the agent installed.
    ExecOutput omarchy(String c, List<String> log) {
      log.add(c);
      Object json = {'ok': true};
      if (c.contains(' status')) {
        json = {
          'ok': true,
          'version': '1.0.0',
          'machine': 'omarchy',
          'hooks': true,
          'claude': true,
          'omarchy': true,
          'last_sync': DateTime.now().millisecondsSinceEpoch ~/ 1000 - 120,
          'last_error': '',
          'pending': 0,
        };
      } else if (c.contains("desktop 'themes'")) {
        json = {
          'ok': true,
          'current': 'Matte Black',
          'themes': ['Matte Black', 'Tokyo Night'],
        };
      } else if (c.contains("desktop 'volume'")) {
        json = {'ok': true, 'volume': 40, 'muted': false};
      }
      return _Computer._out(json);
    }

    testWidgets('sets the computer up and drives the Omarchy desktop', (tester) async {
      final log = <String>[];
      var enrolled = 0;
      await show(
        tester,
        Scaffold(
          body: ListView(
            children: [
              CompanionPanel(
                host: host,
                agent: CompanionAgent((c) async => omarchy(c, log)),
                enroll: () async {
                  enrolled++;
                  store.updateCompanion(
                    store.companion.withMachine('h1').copyWith(hub: SessionsHub.github, repository: 'me/ai-sessions'),
                  );
                  return {'ok': true};
                },
                remove: () async {},
                continueWork: (_) {},
              ),
            ],
          ),
        ),
      );
      expect(find.text('AI is not set up here'), findsOneWidget);
      expect(find.text('Synced 2 min ago'), findsNothing);
      expect(find.text('Lock'), findsNothing);
      await tester.tap(find.text('Set up'));
      await tester.pumpAndSettle();
      expect(enrolled, 1);
      expect(find.text('AI is set up here'), findsOneWidget);
      expect(find.text('Synced 2 min ago'), findsOneWidget);

      await tester.tap(find.text('Lock'));
      await tester.pumpAndSettle();
      expect(log.last, endsWith("desktop 'lock'"));

      await tester.tap(find.text('Theme'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Tokyo Night'));
      await tester.pumpAndSettle();
      expect(log.last, endsWith("desktop 'theme-set' 'Tokyo Night'"));
      expect(find.text('Tokyo Night'), findsOneWidget);

      await tester.enterText(find.byType(TextField), 'tidy my downloads');
      await tester.pump();
      await tester.tap(find.byTooltip('Start'));
      await tester.pumpAndSettle();
      expect(log.last, endsWith("desktop 'agent' 'tidy my downloads'"));
    });

    testWidgets('saving a root password turns root on for the computer', (tester) async {
      store.updateCompanion(store.companion.withMachine('h1'));
      var enrolled = 0;
      await show(
        tester,
        Scaffold(
          body: ListView(
            children: [
              CompanionPanel(
                host: host,
                agent: CompanionAgent((c) async => omarchy(c, [])),
                enroll: () async {
                  enrolled++;
                  return {'ok': true};
                },
                remove: () async {},
                continueWork: (_) {},
              ),
            ],
          ),
        ),
      );
      expect(find.text('Off: sudo asks in the terminal'), findsOneWidget);
      await tester.tap(find.text('Root by fingerprint'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, 'pw');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(companion.rootPassword('h1'), 'pw');
      expect(enrolled, 1);
      expect(find.text('On: sudo asks this phone while it is connected'), findsOneWidget);
    });

    testWidgets('continue work prepares the session and runs its command', (tester) async {
      final ran = <String>[];
      final agent = CompanionAgent(
        (c) async => _Computer._out(
          c.contains('sessions list')
              ? {
                  'sessions': [
                    {
                      'id': 'abc12345',
                      'machine': 'laptop',
                      'cwd': '~/Work/app',
                      'title': 'add dark mode',
                      'branch': 'feat/dark',
                      'updated': 1,
                    },
                  ],
                }
              : {'ok': true, 'command': "cd '/home/amir/Work/app' && claude --resume 'abc12345'"},
        ),
      );
      await show(tester, ContinueWorkScreen(agent: agent, here: 'omarchy', run: (c) async => ran.add(c)));
      expect(find.text('add dark mode'), findsOneWidget);
      expect(find.textContaining('from laptop'), findsOneWidget);
      await tester.tap(find.text('add dark mode'));
      await tester.pumpAndSettle();
      expect(ran, ["cd '/home/amir/Work/app' && claude --resume 'abc12345'"]);
    });

    testWidgets('AI tab: one guided flow, and sessions sync can be turned off', (tester) async {
      await show(tester, const AiHomeScreen());
      expect(find.text('Connect your AI memory'), findsOneWidget, reason: 'the first steps show until done');
      expect(find.text('Use the memory on your computers'), findsOneWidget);
      expect(find.text('Continue work across computers'), findsOneWidget);
      expect(find.text('Not set up'), findsNWidgets(2), reason: 'memory server and sessions backup');
      // No hub yet: nothing to sync.
      await tester.scrollUntilVisible(find.text('Sync sessions'), 200);
      expect(tester.widget<SwitchListTile>(find.widgetWithText(SwitchListTile, 'Sync sessions')).onChanged, isNull);

      store.updateCompanion(store.companion.copyWith(hub: SessionsHub.github, repository: 'me/ai-sessions'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Sync sessions'));
      await tester.pumpAndSettle();
      expect(store.companion.syncSessions, isFalse);

      await tester.scrollUntilVisible(find.text('Answer from the phone'), 200);
      await tester.tap(find.text('Answer from the phone'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('When the computer is locked'));
      await tester.pumpAndSettle();
      expect(store.companion.relay, RelayMode.locked);
    });

    testWidgets("AI tab: the notification sound opens Android's page for Multiplex's channel", (tester) async {
      final calls = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('multiplex/companion-notices'), (call) async {
        calls.add(call.method);
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('multiplex/companion-notices'), null));
      await show(tester, const AiHomeScreen());
      await tester.scrollUntilVisible(find.text('Notification sound'), 200);
      await tester.tap(find.text('Notification sound'));
      await tester.pump();
      expect(calls, contains('soundSettings'));
    });
  });

  testWidgets('the root password dialog fits above the keyboard', (tester) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 2.75;
    tester.view.viewInsets = const FakeViewPadding(bottom: 1000);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => RootPasswordDialog.ask(context, 'omarchy', offerRemember: true),
            child: const Text('ask'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('ask'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Save'), findsOneWidget);
  });
}
