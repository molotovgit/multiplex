// Renders the companion screens with the app's real widgets, theme and
// fonts, for the design file. Not part of the test suite; run with
//   flutter test tool/design_shots/companion_shots_test.dart --dart-define=SHOTS_DIR=<folder>
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:multiplex/app/app_scope.dart';
import 'package:multiplex/app/lock_gate.dart';
import 'package:multiplex/app/theme.dart';
import 'package:multiplex/companion/companion_agent.dart';
import 'package:multiplex/companion/companion_scope.dart';
import 'package:multiplex/companion/companion_service.dart';
import 'package:multiplex/companion/companion_settings.dart';
import 'package:multiplex/companion/github_sign_in.dart';
import 'package:multiplex/companion/live_sessions.dart';
import 'package:multiplex/companion/hindsight.dart';
import 'package:multiplex/data/models.dart';
import 'package:multiplex/data/vault_backend.dart';
import 'package:multiplex/data/vault_store.dart';
import 'package:multiplex/sessions/session_manager.dart';
import 'package:multiplex/src/rust/api/keys.dart';
import 'package:multiplex/src/rust/api/ssh.dart';
import 'package:multiplex/src/rust/api/ssh_types.dart';
import 'package:multiplex/ui/companion/ai_home_screen.dart';
import 'package:multiplex/ui/companion/companion_layer.dart';
import 'package:multiplex/ui/companion/companion_panel.dart';
import 'package:multiplex/ui/companion/continue_work_screen.dart';
import 'package:multiplex/ui/companion/github_sign_in_dialog.dart';
import 'package:multiplex/ui/companion/inbox_sheet.dart';
import 'package:multiplex/ui/companion/live_sessions_screen.dart';
import 'package:multiplex/ui/companion/hindsight_memory_screen.dart';
import 'package:multiplex/ui/companion/hindsight_setup_screen.dart';
import 'package:multiplex/ui/companion/pair_screen.dart';
import 'package:multiplex/ui/companion/root_password_dialog.dart';
import 'package:multiplex/ui/companion/sessions_hub_screen.dart';
import 'package:multiplex/ui/computers/computer_screen.dart';
import 'package:multiplex/ui/files/files_screen.dart';
import 'package:multiplex/ui/hosts/host_editor_screen.dart';
import 'package:multiplex/ui/keyboard/keyboard_settings.dart';
import 'package:multiplex/ui/keyboard/keyboard_settings_screen.dart';
import 'package:multiplex/ui/home/home_shell.dart';
import 'package:multiplex/ui/keys/keychain_screen.dart';
import 'package:multiplex/ui/snippets/snippets_screen.dart';
import 'package:multiplex/ui/hosts/hosts_screen.dart';
import 'package:multiplex/ui/keys/key_creator_screen.dart';
import 'package:multiplex/ui/keys/key_tools.dart';
import 'package:multiplex/ui/sessions/sessions_screen.dart';
import 'package:multiplex/ui/snippets/host_picker.dart';

const _out = String.fromEnvironment('SHOTS_DIR', defaultValue: 'build/design_shots');

class _Unlock extends DeviceUnlock {
  @override
  Future<bool> confirmTo(String reason) async => true;
}

class _Keys implements KeyTools {
  @override
  Future<KeyPairInfo> generate(KeyKind kind, {required String comment, String? passphrase}) async => KeyPairInfo(
    privatePem: 'PRIVATE',
    publicOpenssh: 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIK3vQ9w2mT7xR $comment',
    fingerprint: 'SHA256:sync',
    algorithm: 'ssh-ed25519',
    comment: comment,
    encrypted: false,
  );

  @override
  Future<KeyPairInfo> inspect(String pem, {String? passphrase}) => throw UnimplementedError();

  @override
  bool isEncrypted(String pem) => false;
}

ExecOutput _json(Object o) => ExecOutput(stdout: jsonEncode(o), stderr: '', exitCode: 0, truncated: false);

/// An Omarchy computer with the agent, as the screens see it.
Future<ExecOutput> _omarchy(String c) async {
  if (c.contains('inbox wait')) return Completer<ExecOutput>().future;
  if (c.contains('hindsight status')) return _json(_hindsight);
  if (c.contains(' status')) {
    return _json({
      'ok': true,
      'version': '1.0.0',
      'machine': 'omarchy',
      'hooks': true,
      'claude': true,
      'omarchy': true,
      'last_sync': DateTime.now().millisecondsSinceEpoch ~/ 1000 - 120,
      'last_sync_error': null,
      'tools': ['claude', 'codex'],
      'config': {'tmux': true},
      'pending': 0,
      'hindsight': {'configured': true, 'server': _hsUrl, 'bank': 'amir', 'wired': _hindsight['wired']},
    });
  }
  if (c.endsWith(' tools')) return _json({'ok': true, 'tools': _tools});
  if (c.endsWith(' tmux')) return _json({'ok': true, 'tmux': true, 'tmux_missing': false, 'rc_files': <String>[]});
  if (c.endsWith(' live')) return _json({'ok': true, 'sessions': _running()});
  if (c.contains(' screen ')) return _json({'ok': true, 'text': _screen});
  if (c.contains("desktop 'themes'")) {
    return _json({
      'ok': true,
      'current': 'Matte Black',
      'themes': ['Matte Black', 'Tokyo Night'],
    });
  }
  if (c.contains("desktop 'volume'")) return _json({'ok': true, 'volume': 40});
  if (c.contains('sessions list')) {
    return _json({
      'sessions': [
        {
          'id': 'a1',
          'machine': 'laptop',
          'cwd': '~/Work/multiplex',
          'title': 'Add dark mode to settings',
          'branch': 'feat/dark',
        },
        {'id': 'a2', 'machine': 'omarchy', 'cwd': '~/Work/multiplex', 'title': 'Fix the sync index', 'branch': 'main'},
        {'id': 'a3', 'machine': 'classa', 'cwd': '~/notes', 'title': 'Write the release notes', 'branch': ''},
        {
          'id': 'a4',
          'machine': 'laptop',
          'cwd': '~/Work/multiplex',
          'title': 'Refactor the tunnel list',
          'branch': 'feat/tunnels',
        },
      ],
    });
  }
  return _json({'ok': true});
}

const _tools = [
  {'id': 'claude', 'label': 'Claude Code', 'installed': true, 'enabled': true, 'memory': true, 'relay': true},
  {'id': 'codex', 'label': 'Codex', 'installed': true, 'enabled': true, 'memory': true, 'relay': true},
  {'id': 'gemini', 'label': 'Gemini CLI', 'installed': true, 'enabled': false, 'memory': true},
];

List<Map<String, dynamic>> _running() {
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  Map<String, dynamic> ai(String key, String tool, String cwd, String state, int turn, int ago, String reply, [String title = '']) => {
    'key': key,
    'tool': tool,
    'session_id': key,
    'cwd': cwd,
    'state': state,
    'turn': turn,
    'updated': now - ago,
    'last_reply': reply,
    'attach': 'tmux -L multiplex attach -t $key',
    'title': title,
  };
  return [
    ai(
      'mx-claude-1',
      'claude',
      '~/Work/multiplex',
      'waiting',
      3,
      40,
      'Done: the tunnel list now groups by host, and the 14 widget tests pass. Want me to open a PR?',
      'Group the tunnel list by host',
    ),
    ai('mx-codex-1', 'codex', '~/Work/multiplex/rust', 'working', 1, 8, '', 'Speed up the SFTP listing'),
    ai(
      'mx-claude-2',
      'claude',
      '~/srv/recruiting',
      'asking',
      5,
      90,
      'The migration drops the old leads table. Should I back it up first?',
      'Move leads to the new schema',
    ),
  ];
}

const _screen =
    '> Group the tunnel list by host and keep the order stable\n'
    '\n'
    '● Read lib/ui/tunnels/tunnels_screen.dart\n'
    '● Update(lib/ui/tunnels/tunnels_screen.dart)\n'
    '  └  Updated with 38 additions and 12 removals\n'
    '● Bash(flutter test test/tunnels_test.dart)\n'
    '  └  00:03 +14: All tests passed!\n'
    '\n'
    '● Done: the tunnel list now groups by host, and the\n'
    '  14 widget tests pass. Want me to open a PR?\n'
    '\n'
    '╭──────────────────────────────────────────────╮\n'
    '│ >                                            │\n'
    '╰──────────────────────────────────────────────╯\n'
    '  ? for shortcuts\n';

const _hsUrl = 'http://100.103.245.57:8888';

/// What `hindsight status` says on omarchy: Claude Code, Codex and
/// opencode share the memory.
const _hindsight = {
  'ok': true,
  'configured': true,
  'server': _hsUrl,
  'bank': 'amir',
  'token': true,
  'private': true,
  'tools': [
    {'id': 'claude', 'label': 'Claude Code', 'installed': true, 'supported': true, 'wired': true},
    {'id': 'codex', 'label': 'Codex', 'installed': true, 'supported': true, 'wired': true},
    {'id': 'gemini', 'label': 'Gemini CLI', 'installed': true, 'supported': false, 'wired': false},
    {'id': 'opencode', 'label': 'opencode', 'installed': true, 'supported': true, 'wired': true},
  ],
  'wired': ['claude', 'codex', 'opencode'],
};

/// The Hindsight server, as the phone's Memory screen sees it.
Future<HindsightReply> _hindsightServer(String method, Uri uri, {String? token, Map<String, dynamic>? body}) async {
  final now = DateTime.now().toUtc();
  String at(int minutes) => now.subtract(Duration(minutes: minutes)).toIso8601String();
  Map<String, dynamic> m(String text, String context, int minutes, List<String> tags) =>
      {'id': text.hashCode.toString(), 'text': text, 'context': context, 'mentioned_at': at(minutes), 'tags': tags};
  final memories = [
    m('Commit only as molotovgit; never add AI credit lines to commits or PRs.', 'Claude Code memory note', 12, ['github', 'from:omarchy']),
    m('The PC has about 7 GB of RAM: run tests one at a time, flutter test with --concurrency=1.', 'Claude Code memory note', 45, ['from:omarchy']),
    m('Multiplex design screens live in ~/Documents/multiplex-screens.pen, lane "Companion".', 'Codex session', 130, ['multiplex', 'from:laptop']),
    m('The classa VPS is root@95.111.240.187, Ubuntu 24.04; reach it with `ssh classa`.', 'opencode session', 600, ['classa', 'from:pekka']),
    m('Never change CPU or GPU clocks on this machine.', 'Added from the Multiplex app', 1500, ['from:multiplex-phone']),
  ];
  return switch (uri.path) {
    final p when p.endsWith('/memories/recall') => (status: 200, json: {'results': memories.sublist(0, 3)}),
    final p when p.endsWith('/memories/list') => (status: 200, json: {'items': memories, 'total': 658}),
    final p when p.endsWith('/memories') => (status: 200, json: {'success': true, 'operation_id': 'op'}),
    final p when p.endsWith('/operations') => (
      status: 200,
      json: {
        'operations': [
          if (uri.queryParameters['status'] != 'pending') ...[
            {'id': 'o1', 'operation_type': 'retain', 'status': 'processing', 'created_at': at(1), 'items_count': 11, 'document_id': 'conversation:16a0a90b', 'progress': {'stage': 'storing'}},
          ],
          if (uri.queryParameters['status'] != 'processing') ...[
            {'id': 'o2', 'operation_type': 'retain', 'status': 'pending', 'created_at': at(0), 'items_count': 1, 'document_id': 'multiplex-phone:1765'},
            {'id': 'o3', 'operation_type': 'consolidation', 'status': 'pending', 'created_at': at(3), 'items_count': 1},
          ],
        ],
      },
    ),
    '/health' => (status: 200, json: {'status': 'healthy'}),
    '/v1/default/banks' => (status: 200, json: {'banks': [{'bank_id': 'amir'}]}),
    _ => (status: 404, json: null),
  };
}

/// Connections already open, for the Sessions tab.
class _Open extends SessionManager {
  _Open(super.store, this.open);

  final List<LiveSession> open;

  @override
  List<LiveSession> get sessions => open;

  @override
  LiveSession? sessionFor(String hostId) => open.where((s) => s.host.id == hostId).firstOrNull;
}

/// A connected session that describes itself, as the Sessions card asks.
class _Linked implements SshSession {
  _Linked(this.host, {this.up = true});

  final String host;
  final bool up;

  @override
  bool isConnected() => up;

  /// Files never open: the connection is gone.
  @override
  Future<Never> openFiles() => Completer<Never>().future;

  @override
  SessionInfo info() => SessionInfo(
    host: host,
    port: 22,
    username: 'amir',
    hostKey: const HostKeyInfo(algorithm: 'ssh-ed25519', fingerprint: 'SHA256:test', publicKey: 'ssh-ed25519 AAAA test'),
    kex: 'mlkem768x25519-sha256',
    postQuantum: true,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

Future<void> _loadFonts() async {
  final sdk = Platform.environment['FLUTTER_ROOT'] ?? '${Platform.environment['HOME']}/development/flutter';
  final material = '$sdk/bin/cache/artifacts/material_fonts';
  Future<void> load(String family, List<String> files) async {
    final loader = FontLoader(family);
    for (final f in files) {
      loader.addFont(Future.value(ByteData.sublistView(File(f).readAsBytesSync())));
    }
    await loader.load();
  }

  await load('Roboto', [
    for (final w in ['Regular', 'Medium', 'Bold']) '$material/Roboto-$w.ttf',
  ]);
  await load('MaterialIcons', ['$material/MaterialIcons-Regular.otf']);
  await load('JetBrainsMonoNerd', [
    'assets/fonts/jetbrains-mono-nerd/JetBrainsMonoNLNerdFontMono-Regular.ttf',
    'assets/fonts/jetbrains-mono-nerd/JetBrainsMonoNLNerdFontMono-Bold.ttf',
  ]);
}

void main() {
  late VaultStore store;
  late SessionManager sessions;
  late CompanionService companion;
  final boundary = GlobalKey();

  setUpAll(_loadFonts);

  setUp(() async {
    store = await VaultStore.open(MemoryBackend());
    for (final (id, label, user, address) in [
      ('h1', 'omarchy', 'amir', '192.168.1.20'),
      ('h2', 'classa', 'root', '95.111.240.187'),
      ('h3', 'web', 'deploy', 'web.example.com'),
    ]) {
      store.saveHost(Host(id: id, label: label, address: address, username: user));
    }
    store.updateCompanion(
      const CompanionSettings(
        onboarded: true,
        hindsightUrl: _hsUrl,
        hindsightKey: 'key',
        hindsightMachines: ['h1'],
      ).withMachine('h1'),
    );
    sessions = SessionManager(store);
    companion = CompanionService(store, sessions, notify: (_) async {}, pollGap: Duration.zero);
  });

  tearDown(() => companion.dispose());

  Future<void> shot(WidgetTester tester, String name, Widget home, {Future<void> Function()? act}) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final nav = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: AppScope(
          vault: store,
          manager: sessions,
          child: MaterialApp(
            navigatorKey: nav,
            debugShowCheckedModeBanner: false,
            theme: AppTheme.build(store.activeTheme),
            home: home,
            builder: (context, child) => CompanionScope(
              service: companion,
              child: InboxPill(navigatorKey: nav, child: child!),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    if (act != null) {
      await act();
      await tester.pumpAndSettle();
    }
    final render = boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final bytes = await tester.runAsync(() async {
      final image = await render.toImage(pixelRatio: 3);
      return (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
    });
    File('$_out/$name.png')
      ..createSync(recursive: true)
      ..writeAsBytesSync(bytes!);
    // Let toasts and other timers run out before the tree goes.
    await tester.pump(const Duration(seconds: 15));
  }

  void ask(List<Map<String, dynamic>> requests, {bool status = false}) {
    var given = false;
    companion.watch(
      's',
      'h1',
      CompanionAgent((c) {
        if (c.contains('inbox wait')) {
          if (given) return Completer<ExecOutput>().future;
          given = true;
          return Future.value(_json({'requests': requests, 'notices': <Object>[]}));
        }
        if (status) return _omarchy(c);
        return Future.value(_json({'ok': true}));
      }),
    );
  }

  final question = {
    'id': 'q1aaaa',
    'kind': 'question',
    'machine': 'omarchy',
    'cwd': '~/Work/multiplex',
    'created': 1,
    'questions': [
      {
        'question': 'Which database should the sync index use?',
        'header': 'Database',
        'multiSelect': false,
        'options': [
          {'label': 'SQLite', 'description': 'One file, nothing to run'},
          {'label': 'Postgres', 'description': 'Needs a server'},
        ],
      },
    ],
  };
  final permission = {
    'id': 'p1aaaa',
    'kind': 'permission',
    'machine': 'omarchy',
    'cwd': '~/Work/multiplex',
    'created': 2,
    'tool': 'Bash',
    'detail': 'rm -rf build/ .dart_tool/',
    'description': 'Remove old build output',
  };
  final sudo = {'id': 's1aaaa', 'kind': 'sudo', 'machine': 'omarchy', 'created': 3, 'command': 'pacman -Syu'};

  testWidgets('AI memory setup · first run', (tester) async {
    store.updateCompanion(const CompanionSettings());
    await shot(
      tester,
      'c50-memory-setup',
      const HindsightSetupScreen(firstRun: true, send: _hindsightServer),
      act: () async {
        await tester.enterText(find.byKey(const ValueKey('hindsight-url')), _hsUrl);
        await tester.enterText(find.byKey(const ValueKey('hindsight-key')), 'hs-0123456789abcdef');
        await tester.tap(find.text('Test connection'));
        await tester.pumpAndSettle();
        FocusManager.instance.primaryFocus?.unfocus();
      },
    );
  });

  for (final (i, name, tab) in [(0, 'c51-memory-search', 'Search'), (1, 'c52-memory-recent', 'Recent'), (2, 'c53-memory-add', 'Add'), (3, 'c54-memory-pending', 'Pending')]) {
    testWidgets('memory · $tab', (tester) async {
      await shot(
        tester,
        name,
        HindsightMemoryScreen(
          client: HindsightClient(url: _hsUrl, apiKey: 'key', bank: 'amir', send: _hindsightServer),
          initialTab: i,
        ),
        act: switch (i) {
          0 => () async {
            await tester.enterText(find.byType(TextField), 'how do I run the tests');
            await tester.testTextInput.receiveAction(TextInputAction.search);
            await tester.pumpAndSettle();
            FocusManager.instance.primaryFocus?.unfocus();
          },
          2 => () async {
            await tester.enterText(find.byType(TextField).last, 'Releases go out on Fridays after the tests pass on CI.');
            FocusManager.instance.primaryFocus?.unfocus();
          },
          _ => null,
        },
      );
    });
  }

  testWidgets('sessions hub · GitHub', (tester) async {
    store.updateCompanion(const CompanionSettings());
    await shot(
      tester,
      'c01-sessions-hub-github',
      SessionsHubScreen(keys: _Keys()),
      act: () async {
        await tester.enterText(find.byType(TextField).first, 'molotovgit/ai-sessions');
        await tester.tap(find.text('Continue'));
        await tester.pumpAndSettle();
        FocusManager.instance.primaryFocus?.unfocus();
      },
    );
  });

  testWidgets('sessions hub · server', (tester) async {
    store.updateCompanion(const CompanionSettings(hubHostId: 'h2'));
    await shot(
      tester,
      'c02-sessions-hub-server',
      SessionsHubScreen(keys: _Keys()),
      act: () => tester.tap(find.text('Your server')),
    );
  });

  testWidgets('new key · post-quantum offered', (tester) async {
    await shot(tester, 'c25-key-creator', const KeyCreatorScreen(tools: NativeKeyTools()));
  });

  testWidgets('sessions hub · GitHub code', (tester) async {
    store.updateCompanion(const CompanionSettings());
    final signIn = GitHubSignIn(
      send: (method, uri, {token, form, json}) async => (
        status: 200,
        json: <String, dynamic>{
          'device_code': 'd',
          'user_code': '5938-4693',
          'verification_uri': 'https://github.com/login/device',
          'interval': 5,
          'expires_in': 900,
        },
      ),
      wait: (_) => Completer<void>().future,
    );
    await shot(
      tester,
      'c24-sessions-hub-github-code',
      SessionsHubScreen(keys: _Keys()),
      act: () async {
        unawaited(
          showDialog<void>(
            context: tester.element(find.byType(SessionsHubScreen)),
            builder: (_) => TickerMode(
              enabled: false,
              child: GitHubSignInDialog(publicKey: 'ssh-ed25519 AAAA', signIn: signIn),
            ),
          ),
        );
      },
    );
  });

  testWidgets('inbox pill', (tester) async {
    ask([question, permission]);
    await shot(tester, 'c03-inbox-pill', const HostsScreen());
  });

  testWidgets('inbox · question', (tester) async {
    ask([question]);
    await shot(
      tester,
      'c04-inbox-question',
      Scaffold(body: InboxSheet(unlock: _Unlock())),
      act: () => tester.tap(find.text('SQLite')),
    );
  });

  testWidgets('inbox · permission and root', (tester) async {
    ask([permission, sudo]);
    await shot(tester, 'c05-inbox-permission-root', Scaffold(body: InboxSheet(unlock: _Unlock())));
  });

  testWidgets('root password', (tester) async {
    await shot(
      tester,
      'c06-root-password',
      Builder(
        builder: (context) => Scaffold(
          appBar: AppBar(title: const Text('omarchy')),
          body: Center(
            child: TextButton(
              onPressed: () => RootPasswordDialog.ask(context, 'omarchy', offerRemember: true),
              child: const Text('open'),
            ),
          ),
        ),
      ),
      act: () async {
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), 'secret12');
        FocusManager.instance.primaryFocus?.unfocus();
      },
    );
  });

  Widget panel() => Scaffold(
    appBar: AppBar(title: const Text('omarchy')),
    body: ListView(
      children: [
        CompanionPanel(
          host: store.host('h1')!,
          agent: CompanionAgent(_omarchy),
          enroll: () async => {'ok': true},
          remove: () async {},
          continueWork: (_) {},
        ),
      ],
    ),
  );

  testWidgets('computer page · AI, connected', (tester) async {
    store.updateCompanion(store.companion.withRootPassword('h1', 'x'));
    await shot(tester, 'c07-companion', panel());
  });

  testWidgets('computer page · AI · AI tools', (tester) async {
    await shot(
      tester,
      'c07b-companion-ai-tools',
      panel(),
      act: () => tester.scrollUntilVisible(find.text('Running AIs'), 300, scrollable: find.byType(Scrollable).first),
    );
  });

  testWidgets('computer page · AI · not set up', (tester) async {
    store.updateCompanion(const CompanionSettings(onboarded: true));
    await shot(tester, 'c08-companion-not-set-up', panel());
  });

  testWidgets('continue work', (tester) async {
    await shot(
      tester,
      'c09-continue-work',
      ContinueWorkScreen(agent: CompanionAgent(_omarchy), here: 'omarchy', run: (_) async {}),
    );
  });

  testWidgets('AI tab · first steps', (tester) async {
    store.updateCompanion(const CompanionSettings());
    await shot(tester, 'c14-ai-tab-first-steps', const AiHomeScreen());
  });

  testWidgets('AI tab · in use', (tester) async {
    store.updateCompanion(store.companion.copyWith(hub: SessionsHub.github, repository: 'molotovgit/ai-sessions'));
    ask([question], status: true);
    await shot(tester, 'c15-ai-tab', const AiHomeScreen());
  });

  testWidgets('AI tab · add a computer', (tester) async {
    store.updateCompanion(store.companion.copyWith(hub: SessionsHub.github, repository: 'molotovgit/ai-sessions'));
    await shot(
      tester,
      'c16-add-computer',
      const AiHomeScreen(),
      act: () async {
        await tester.scrollUntilVisible(find.text('Add a computer'), 200);
        await tester.tap(find.text('Add a computer'));
        await tester.pumpAndSettle();
      },
    );
  });

  testWidgets('running AIs', (tester) async {
    await shot(tester, 'c18-running-ais', LiveSessionsScreen(agent: CompanionAgent(_omarchy), machineName: 'omarchy'));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('pair a computer', (tester) async {
    await shot(tester, 'c17-pair', const PairScreen());
  });

  void pairedByProgram() => store.saveHost(
    store.host('h1')!.copyWith(computer: true, tailscaleName: () => 'omarchy', mac: () => 'a8:a1:59:12:34:56', pairedAs: () => 'Galaxy S21 FE'),
  );

  testWidgets('home', (tester) async {
    pairedByProgram();
    await shot(tester, 'c27-home', const HostsScreen());
  });

  testWidgets('new server', (tester) async {
    await shot(tester, 'c28-new-server', const HostEditorScreen());
  });

  testWidgets('new server · more', (tester) async {
    await shot(tester, 'c28b-new-server-more', const HostEditorScreen(), act: () => tester.scrollUntilVisible(find.text('Favourite'), 300, scrollable: find.byType(Scrollable).first));
  });

  testWidgets('connection details', (tester) async {
    await shot(tester, 'c29-connection-details', HostEditorScreen(host: store.host('h2')));
  });

  testWidgets("a server's menu", (tester) async {
    await shot(tester, 'c30-server-menu', const HostsScreen(), act: () => tester.tap(find.byTooltip('Actions for classa')));
  });

  testWidgets('sessions', (tester) async {
    pairedByProgram();
    sessions = _Open(store, [
      LiveSession(id: 's1', host: store.host('h1')!, ssh: _Linked('192.168.1.20')),
      LiveSession(id: 's2', host: store.host('h2')!, ssh: _Linked('95.111.240.187')),
    ]);
    await shot(tester, 'c31-sessions', const SessionsScreen());
    await tester.pumpWidget(const SizedBox());
    sessions.dispose();
  });

  testWidgets('home · three tabs, open now', (tester) async {
    pairedByProgram();
    sessions = _Open(store, [
      LiveSession(id: 's1', host: store.host('h1')!, ssh: _Linked('192.168.1.20')),
      LiveSession(id: 's2', host: store.host('h2')!, ssh: _Linked('95.111.240.187')),
    ]);
    await shot(tester, 'c37-home-open-now', const HomeShell());
    await tester.pumpWidget(const SizedBox());
    sessions.dispose();
  });

  for (final (name, target) in [('c38b-settings-keyboard', 'Terminal keyboard'), ('c38c-settings-about', 'About Multiplex')]) {
    testWidgets('settings · $target', (tester) async {
      await shot(tester, name, const HomeShell(), act: () async {
        await tester.tap(find.text('Settings').last);
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(find.text(target), 300, scrollable: find.byType(Scrollable).last);
      });
    });
  }

  /// [screen] as it opens from Settings › Tools: pushed, with a back arrow.
  Future<void> fromTools(WidgetTester tester, String name, Widget screen, {Future<void> Function()? then}) =>
      shot(tester, name, const Scaffold(), act: () async {
        unawaited(tester.state<NavigatorState>(find.byType(Navigator).first).push(MaterialPageRoute<void>(builder: (_) => screen)));
        await tester.pumpAndSettle();
        if (then != null) await then();
      });

  void fillTools() {
    // Snippets: the app's own examples are there already.
    for (final (id, name) in [('k1', 'Omarchy phone key'), ('k2', 'classa')]) {
      store.saveKey(StoredKey(
        id: id,
        name: name,
        privatePem: '',
        publicOpenssh: 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGx $name',
        fingerprint: 'SHA256:4f2cX0d1q9TzVbY8mPZ3hQ7cJk2Lr5uN6wE1aS0dFgH',
        algorithm: 'ed25519',
        createdAt: DateTime(2026, 11, 20),
      ));
    }
    for (final (host, port) in [('95.111.240.187', 22), ('192.168.1.20', 22)]) {
      store.trustHostKey(host, port, const HostKeyInfo(algorithm: 'ssh-ed25519', fingerprint: 'SHA256:pQ1xY7mZ0cJ3kL9vT2bN8rW4sE6uH5aD1fG0iO2nM3', publicKey: 'ssh-ed25519 AAAA'));
    }
  }

  testWidgets('tools · snippets', (tester) async {
    fillTools();
    await fromTools(tester, 'c39-snippets', const SnippetsScreen());
  });

  for (final (i, name) in [(0, 'c40-keychain-keys'), (1, 'c40b-keychain-codes'), (2, 'c40c-keychain-known-hosts')]) {
    testWidgets('tools · keychain $i', (tester) async {
      fillTools();
      await fromTools(tester, name, const KeychainScreen(), then: () async {
        await tester.tap(find.byType(Tab).at(i));
        await tester.pumpAndSettle();
      });
    });
  }

  testWidgets('open now · all, nothing open', (tester) async {
    await fromTools(tester, 'c41-sessions-empty', const SessionsScreen());
  });

  testWidgets('settings · tools', (tester) async {
    await shot(tester, 'c38-settings-tools', const HomeShell(), act: () => tester.tap(find.text('Settings').last));
  });

  testWidgets('sessions · dropped', (tester) async {
    sessions = _Open(store, [LiveSession(id: 's2', host: store.host('h2')!, ssh: _Linked('95.111.240.187', up: false))]);
    await shot(tester, 'c31b-sessions-dropped', const SessionsScreen());
    await tester.pumpWidget(const SizedBox());
    sessions.dispose();
  });

  testWidgets('files · dropped', (tester) async {
    final dropped = LiveSession(id: 's2', host: store.host('h2')!, ssh: _Linked('95.111.240.187', up: false));
    sessions = _Open(store, [dropped]);
    await shot(tester, 'c34-files-dropped', TickerMode(enabled: false, child: FilesScreen(session: dropped)));
    await tester.pumpWidget(const SizedBox());
    sessions.dispose();
  });

  testWidgets('keyboard · split for two thumbs', (tester) async {
    const KeyboardSettings(split: KeyboardSplitMode.always).saveTo(store);
    await shot(
      tester,
      'c35-keyboard-split',
      const KeyboardSettingsScreen(),
      act: () => tester.scrollUntilVisible(find.text('Split keyboard'), 200, scrollable: find.byType(Scrollable).first),
    );
  });

  testWidgets('AI tab · this phone', (tester) async {
    pairedByProgram();
    await shot(
      tester,
      'c36-ai-tab-phone',
      const AiHomeScreen(),
      act: () => tester.scrollUntilVisible(find.text('Notification sound'), 200, scrollable: find.byType(Scrollable).first),
    );
  });

  testWidgets('running AIs · none yet', (tester) async {
    final agent = CompanionAgent((c) async => c.endsWith(' live') ? _json({'ok': true, 'sessions': []}) : _omarchy(c));
    await shot(tester, 'c32-running-ais-none', LiveSessionsScreen(agent: agent, machineName: 'omarchy', host: store.host('h1')));
  });

  testWidgets('pick a computer or server', (tester) async {
    pairedByProgram();
    await shot(
      tester,
      'c33-host-picker',
      Builder(builder: (context) => Scaffold(body: TextButton(onPressed: () => HostPicker.pick(context, title: 'Run on which computer or server?'), child: const Text('Run')))),
      act: () => tester.tap(find.text('Run')),
    );
  });

  testWidgets('home · add', (tester) async {
    await shot(tester, 'c26-home-add', const HostsScreen(), act: () => tester.tap(find.widgetWithText(FloatingActionButton, 'Add')));
  });

  testWidgets('AI tab · a computer with the full program', (tester) async {
    pairedByProgram();
    store.updateCompanion(store.companion.copyWith(hub: SessionsHub.github, repository: 'molotovgit/ai-sessions'));
    ask([], status: true);
    await shot(tester, 'c21-ai-tab-computer', const AiHomeScreen(), act: () => tester.scrollUntilVisible(find.text('Add a computer'), 200));
  });

  testWidgets('computer page', (tester) async {
    pairedByProgram();
    await shot(tester, 'c23-computer-page', const ComputerScreen(hostId: 'h1'));
  });

  testWidgets('computer page · lend the phone', (tester) async {
    pairedByProgram();
    await shot(tester, 'c23b-computer-page-lend', const ComputerScreen(hostId: 'h1'), act: () => tester.scrollUntilVisible(find.text('Wake'), 300));
  });
}
