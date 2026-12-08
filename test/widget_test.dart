import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:multiplex/app/multiplex_app.dart';
import 'package:multiplex/data/vault_backend.dart';
import 'package:multiplex/data/vault_store.dart';
import 'package:multiplex/sessions/session_manager.dart';

void main() {
  testWidgets('the app opens on Home with three places, and the tools in Settings', (tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final store = await VaultStore.open(MemoryBackend());
    final sessions = SessionManager(store);
    await tester.pumpWidget(MultiplexApp(store: store, sessions: sessions));
    await tester.pumpAndSettle();
    final bar = tester.widget<NavigationBar>(find.byType(NavigationBar));
    expect([for (final d in bar.destinations) (d as NavigationDestination).label], ['Home', 'AI', 'Settings']);
    await tester.tap(find.text('Settings').last);
    await tester.pumpAndSettle();
    for (final tool in ['Snippets', 'Keychain', 'Recordings']) {
      expect(find.text(tool), findsOneWidget, reason: tool);
    }
    sessions.dispose();
  });
}
