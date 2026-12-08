import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:multiplex/app/app_scope.dart';
import 'package:multiplex/app/theme.dart';
import 'package:multiplex/app/theme_spec.dart';
import 'package:multiplex/data/models.dart';
import 'package:multiplex/data/vault_backend.dart';
import 'package:multiplex/data/vault_store.dart';
import 'package:multiplex/sessions/session_manager.dart';
import 'package:multiplex/src/rust/api/ssh_types.dart';
import 'package:multiplex/ui/home/open_now_section.dart';
import 'package:multiplex/ui/sessions/sessions_screen.dart';

import 'split_terminal_features_test.dart' show TestSessions, UpSsh;

class _Ssh extends UpSsh {
  @override
  SessionInfo info() => const SessionInfo(
    host: 'web',
    port: 22,
    username: 'me',
    hostKey: HostKeyInfo(algorithm: 'ssh-ed25519', fingerprint: 'SHA256:test', publicKey: 'ssh-ed25519 AAAA'),
    kex: '',
    postQuantum: false,
  );
}

Future<TestSessions> _show(WidgetTester tester, List<LiveSession> open) async {
  final store = await VaultStore.open(MemoryBackend());
  final sessions = TestSessions(store);
  sessions.added.addAll(open);
  addTearDown(sessions.dispose);
  await tester.pumpWidget(AppScope(
    vault: store,
    manager: sessions,
    child: MaterialApp(
      theme: AppTheme.build(BuiltInThemes.matteBlack),
      home: const Scaffold(body: SingleChildScrollView(child: OpenNowSection())),
    ),
  ));
  await tester.pump();
  return sessions;
}

void main() {
  testWidgets('nothing open, or only a computer: no Open now section', (tester) async {
    await _show(tester, [LiveSession(id: 'b', host: const Host(id: 'h2', label: 'Desk', address: 'desk', computer: true), ssh: _Ssh())]);
    expect(find.text('Open now'), findsNothing);
  });

  testWidgets('each open server gets a row; computers keep their own card; All opens the list', (tester) async {
    await _show(tester, [
      LiveSession(id: 'a', host: const Host(id: 'h1', label: 'Web', address: 'web'), ssh: _Ssh()),
      LiveSession(id: 'b', host: const Host(id: 'h2', label: 'Desk', address: 'desk', computer: true), ssh: _Ssh()),
    ]);
    expect(find.text('Open now'), findsOneWidget);
    expect(find.text('Web'), findsOneWidget);
    expect(find.text('Connected · tap for a terminal'), findsOneWidget);
    expect(find.text('Desk'), findsNothing);
    await tester.tap(find.text('All'));
    await tester.pumpAndSettle();
    expect(find.byType(SessionsScreen), findsOneWidget);
  });
}
