@TestOn('linux')
library;

// The phone's half of the companion without a phone: the app's inbox and
// companion service, talking over real SSH to a computer that runs the real
// agent. Only the fingerprint is simulated. With MULTIPLEX_REAL_CLAUDE=1 a
// real Claude Code run (it uses the account's quota) asks the phone too.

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
import 'package:multiplex/data/models.dart';
import 'package:multiplex/data/vault_backend.dart';
import 'package:multiplex/data/vault_store.dart';
import 'package:multiplex/sessions/session_manager.dart';
import 'package:multiplex/ui/companion/inbox_sheet.dart';

import 'security/fakes.dart';
import 'support/machine.dart';

const _rootPassword = 'correct horse battery';

void main() {
  // Real time: the other side is a real computer, not a fake clock.
  LiveTestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late Machine omarchy;
  late CompanionAgent agent;
  late String program;

  setUpAll(() async {
    if (!canRunMachines()) return;
    root = await Directory.systemTemp.createTemp('mx-phone');
    final phoneKey = '${root.path}/phone';
    await Process.run('ssh-keygen', ['-q', '-t', 'ed25519', '-N', '', '-f', phoneKey]);
    omarchy = Machine('omarchy', 30000 + pid % 20000 + 7, root.path, phoneKey);
    await omarchy.start();
    program = '${omarchy.home}/.local/share/multiplex/multiplex-agent';
    agent = omarchy.agent(File('companion/agent/multiplex_agent.py').readAsStringSync());
    await agent.install();
    final setup = await agent.setup(
      machine: 'omarchy',
      settings: const CompanionSettings(onboarded: true),
      remote: null,
      hasKey: false,
      root: true,
    );
    expect(setup['config'], containsPair('root', true));
  });

  tearDownAll(() async {
    if (!canRunMachines()) return;
    omarchy.stop();
    await root.delete(recursive: true);
  });

  /// Lets real time pass, redrawing, until [done] or [limit].
  Future<void> until(WidgetTester tester, bool Function() done, {int limit = 90}) async {
    final end = DateTime.now().add(Duration(seconds: limit));
    while (!done()) {
      if (DateTime.now().isAfter(end)) fail('timed out');
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await tester.pump();
    }
  }

  /// The phone: the inbox sheet on screen, watching the computer.
  Future<(CompanionService, FakeUnlock, List<String>)> phone(WidgetTester tester) async {
    tester.view.physicalSize = const Size(420, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final store = await VaultStore.open(MemoryBackend());
    store.saveHost(Host(id: 'h1', label: 'omarchy', address: '127.0.0.1', username: 'me'));
    store.updateCompanion(const CompanionSettings(onboarded: true).withMachine('h1'));
    final posted = <String>[];
    final service = CompanionService(
      store,
      SessionManager(store),
      notify: (title, body) async => posted.add(title),
      pollGap: Duration.zero,
    );
    final unlock = FakeUnlock();
    await tester.pumpWidget(
      AppScope(
        vault: store,
        manager: SessionManager(store),
        child: MaterialApp(
          theme: AppTheme.build(store.activeTheme),
          home: CompanionScope(
            service: service,
            child: Scaffold(body: InboxSheet(unlock: unlock)),
          ),
        ),
      ),
    );
    final heartbeat = File('${omarchy.home}/.local/state/multiplex/phone.seen');
    if (heartbeat.existsSync()) heartbeat.deleteSync();
    service.watch('omarchy', 'h1', agent);
    addTearDown(service.dispose);
    // The computer counts the phone as watching once its first poll lands.
    await until(tester, heartbeat.existsSync);
    return (service, unlock, posted);
  }

  /// Waits for [pending], redrawing meanwhile.
  Future<T> settle<T extends Object>(WidgetTester tester, Future<T> pending) async {
    T? out;
    unawaited(pending.then((o) => out = o));
    await until(tester, () => out != null);
    return out!;
  }

  testWidgets('sudo asks the phone, which answers with the saved password after a fingerprint', (tester) async {
    final (service, unlock, posted) = await phone(tester);
    service.saveRootPassword('h1', _rootPassword);

    // What sudo -A does: run the askpass program and read its answer.
    var askpass = omarchy.run('$program askpass "[sudo] password for me: "');
    await until(tester, () => find.text('Run as root?').evaluate().isNotEmpty);
    expect(posted, contains('Claude on omarchy'));
    await tester.tap(find.text('Approve'));
    final out = await settle(tester, askpass);
    expect(out.exitCode, 0);
    expect(out.stdout.trim(), _rootPassword);
    expect(unlock.reasons, ['Run as root on omarchy']);
    await until(tester, () => find.text('Run as root?').evaluate().isEmpty);

    // Denied: sudo gets no password.
    askpass = omarchy.run('$program askpass "[sudo] password for me: "');
    await until(tester, () => find.text('Run as root?').evaluate().isNotEmpty);
    await tester.tap(find.text('Deny'));
    final denied = await settle(tester, askpass);
    expect(denied.exitCode, isNot(0));
    expect(denied.stdout.trim(), isEmpty);
  }, skip: !canRunMachines());

  testWidgets('a question from Claude is answered on the phone', (tester) async {
    await phone(tester);
    // The hook input Claude Code sends for AskUserQuestion.
    final input = jsonEncode({
      'session_id': 'f4270f03-85ac-472f-a2c6-5ade8be00945',
      'cwd': '${omarchy.home}/Work/app',
      'hook_event_name': 'PreToolUse',
      'tool_name': 'AskUserQuestion',
      'tool_input': {
        'questions': [
          {
            'question': 'Which database should the sync index use?',
            'header': 'Database',
            'multiSelect': false,
            'options': [
              {'label': 'SQLite', 'description': 'One file'},
              {'label': 'Postgres', 'description': 'Needs a server'},
            ],
          },
        ],
      },
    });
    final hook = omarchy.runWithInput('$program hook ask', input);
    await until(tester, () => find.text('Postgres').evaluate().isNotEmpty);
    await tester.tap(find.text('Postgres'));
    await tester.pump();
    await tester.tap(find.text('Send'));
    final out = await settle(tester, hook);
    final decision = jsonDecode(out.stdout)['hookSpecificOutput'] as Map<String, dynamic>;
    expect(decision['permissionDecision'], 'allow');
    expect(decision['updatedInput']['answers'], {'Which database should the sync index use?': 'Postgres'});
  }, skip: !canRunMachines());

  final realClaude =
      Platform.environment['MULTIPLEX_REAL_CLAUDE'] == '1' &&
      Process.runSync('sh', ['-c', 'command -v claude']).exitCode == 0;

  testWidgets('Claude Code waits for the phone to allow a command', (tester) async {
    final (_, unlock, posted) = await phone(tester);
    final work = Directory('${omarchy.home}/Work/app')..createSync(recursive: true);
    String hook(String event) => 'HOME=${omarchy.home} $program hook $event';
    final settings = File('${root.path}/claude-settings.json')
      ..writeAsStringSync(
        jsonEncode({
          'hooks': {
            'PermissionRequest': [
              {
                'hooks': [
                  {'type': 'command', 'command': hook('permission'), 'timeout': 120},
                ],
              },
            ],
            'Stop': [
              {
                'hooks': [
                  {'type': 'command', 'command': hook('stop')},
                ],
              },
            ],
          },
        }),
      );
    final claude = Process.run('claude', [
      '-p',
      '--model',
      'haiku',
      '--settings',
      settings.path,
      '--permission-mode',
      'default',
      'Run this exact command with the Bash tool: echo phone-ok > ${work.path}/proof.txt . Then reply DONE.',
    ], workingDirectory: work.path);
    await until(tester, () => find.text('Allow Bash?').evaluate().isNotEmpty, limit: 120);
    await tester.tap(find.text('Allow'));
    await settle(tester, claude);
    expect(File('${work.path}/proof.txt').readAsStringSync().trim(), 'phone-ok');
    expect(unlock.reasons, ['Allow Bash']);
    await until(tester, () => posted.contains('Claude finished on omarchy'));
  }, skip: !realClaude);
}
