import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:multiplex/app/app_scope.dart';
import 'package:multiplex/app/theme.dart';
import 'package:multiplex/companion/companion_scope.dart';
import 'package:multiplex/companion/companion_service.dart';
import 'package:multiplex/data/models.dart';
import 'package:multiplex/data/vault_backend.dart';
import 'package:multiplex/data/vault_store.dart';
import 'package:multiplex/platform/incoming_actions.dart';
import 'package:multiplex/platform/incoming_actions_handler.dart';
import 'package:multiplex/sessions/session_manager.dart';
import 'package:multiplex/src/rust/api/ssh.dart';
import 'package:multiplex/src/rust/api/ssh_types.dart';
import 'package:multiplex/ui/companion/ai_home_screen.dart';
import 'package:multiplex/ui/companion/companion_panel.dart';
import 'package:multiplex/ui/companion/live_sessions_screen.dart';
import 'package:multiplex/ui/computers/computer_screen.dart';
import 'package:multiplex/ui/home/home_shell.dart';

const _desk = Host(id: 'c', label: 'Desk', address: 'desk', username: 'me', computer: true);

/// A companion computer that is connected and runs no AI right now.
class _Companion implements SshSession {
  @override
  bool isConnected() => true;

  @override
  SessionInfo info() => const SessionInfo(
    host: 'desk',
    port: 22,
    username: 'me',
    hostKey: HostKeyInfo(algorithm: 'ssh-ed25519', fingerprint: 'SHA256:test', publicKey: 'ssh-ed25519 AAAA test'),
    kex: 'mlkem768x25519-sha256',
    postQuantum: true,
  );

  @override
  Future<ExecOutput> exec({required String command, required int maxBytes}) async =>
      ExecOutput(stdout: jsonEncode({'ok': true, 'sessions': []}), stderr: '', exitCode: 0, truncated: false);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// The connection to the desk, already open (and nothing else to show).
class _Connected extends SessionManager {
  _Connected(super.store);

  final _open = LiveSession(id: 's-c', host: _desk, ssh: _Companion());

  @override
  LiveSession? sessionFor(String hostId) => hostId == _open.host.id ? _open : null;
}

/// What Android hands the app, given by the test.
class _Incoming implements IncomingChannel {
  final waiting = <IncomingAction>[];
  void Function()? _onChanged;

  void push(IncomingAction action) {
    waiting.add(action);
    _onChanged?.call();
  }

  @override
  void listen(void Function() onChanged) => _onChanged = onChanged;

  @override
  void stop() => _onChanged = null;

  @override
  Future<List<IncomingAction>> take() async {
    final all = List.of(waiting);
    waiting.clear();
    return all;
  }
}

void main() {
  late VaultStore store;
  late SessionManager sessions;
  late CompanionService companion;
  late _Incoming incoming;

  Future<void> open(WidgetTester tester, {required bool hasCompanion}) async {
    tester.view.physicalSize = const Size(420, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    store = await VaultStore.open(MemoryBackend());
    store.saveHost(_desk);
    store.updateCompanion(store.companion.copyWith(onboarded: true, machines: [if (hasCompanion) _desk.id]));
    sessions = _Connected(store);
    companion = CompanionService(store, sessions, notify: (_, _) async {});
    incoming = _Incoming();
    await tester.pumpWidget(
      AppScope(
        vault: store,
        manager: sessions,
        child: MaterialApp(
          theme: AppTheme.build(store.activeTheme),
          builder: (context, child) => CompanionScope(service: companion, child: child!),
          home: IncomingActionsHandler(channel: incoming, child: const HomeShell()),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// Takes the tree down, so polling screens stop their timers.
  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
    companion.dispose();
    sessions.dispose();
  }

  testWidgets("a computer's AI is on its own page, not a page of its own", (tester) async {
    await open(tester, hasCompanion: true);
    await tester.tap(find.text('Desk'));
    await tester.pumpAndSettle();
    final page = find.byType(ComputerScreen);
    final ai = find.descendant(of: page, matching: find.byType(CompanionPanel));
    await tester.scrollUntilVisible(ai, 120, scrollable: find.descendant(of: page, matching: find.byType(Scrollable)).first);
    expect(find.descendant(of: ai, matching: find.text('AI is set up here')), findsOneWidget);
    // The desktop is on the same page: nothing to hop back to.
    expect(find.text('Desktop, files and more'), findsNothing);
    expect(find.descendant(of: page, matching: find.text('Desktop')), findsOneWidget);
    await close(tester);
  });

  testWidgets("the AI tab's computer row opens the computer's page", (tester) async {
    await open(tester, hasCompanion: true);
    HomeShell.showAi(tester.element(find.byType(HomeShell)));
    await tester.pumpAndSettle();
    final row = find.descendant(of: find.byType(AiHomeScreen), matching: find.text('Desk'));
    await tester.scrollUntilVisible(row, 120, scrollable: find.descendant(of: find.byType(AiHomeScreen), matching: find.byType(Scrollable)).first);
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(find.byType(ComputerScreen), findsOneWidget);
    await close(tester);
  });

  testWidgets('the AI tab lists a paired computer before its AI is set up', (tester) async {
    await open(tester, hasCompanion: false);
    HomeShell.showAi(tester.element(find.byType(HomeShell)));
    await tester.pumpAndSettle();
    final ai = find.byType(AiHomeScreen);
    final row = find.descendant(of: ai, matching: find.text('AI not set up'));
    await tester.scrollUntilVisible(row, 120, scrollable: find.descendant(of: ai, matching: find.byType(Scrollable)).first);
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(find.byType(ComputerScreen), findsOneWidget);
    await close(tester);
  });

  testWidgets('the Agents shortcut goes the same way', (tester) async {
    await open(tester, hasCompanion: false);
    incoming.push(const GoAction('c', 'agents'));
    await tester.pumpAndSettle();
    // No AI there yet: its page, where it is set up.
    expect(find.byType(ComputerScreen).hitTestable(), findsOneWidget);
    await close(tester);

    await open(tester, hasCompanion: true);
    incoming.push(const GoAction('c', 'agents'));
    await tester.pumpAndSettle();
    expect(tester.widget<LiveSessionsScreen>(find.byType(LiveSessionsScreen)).machineName, 'Desk');
    await close(tester);
  });
}
