import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:multiplex/app/theme.dart';
import 'package:multiplex/data/vault_backend.dart';
import 'package:multiplex/data/vault_store.dart';
import 'package:multiplex/ui/companion/ai_message_box.dart';

void main() {
  late VaultStore store;
  setUp(() async => store = await VaultStore.open(MemoryBackend()));

  Future<TextEditingController> show(WidgetTester tester, {void Function(String)? onSend, bool ready = true, bool sending = false}) async {
    final box = TextEditingController();
    addTearDown(box.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.build(store.activeTheme),
        home: Scaffold(
          body: AiMessageBox(controller: box, hint: 'Message Claude Code', onSend: onSend, ready: ready, sending: sending),
        ),
      ),
    );
    return box;
  }

  IconButton button(WidgetTester tester) => tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.arrow_upward));

  testWidgets('the send button wakes once something is typed, and sends it trimmed', (tester) async {
    final sent = <String>[];
    await show(tester, onSend: sent.add);
    expect(find.text('Message Claude Code'), findsOneWidget);
    expect(button(tester).onPressed, isNull);
    await tester.enterText(find.byType(TextField), '   ');
    await tester.pump();
    expect(button(tester).onPressed, isNull);
    await tester.enterText(find.byType(TextField), '  go on\n');
    await tester.pump();
    await tester.tap(find.byTooltip('Send'));
    expect(sent, ['go on']);
  });

  testWidgets('while the AI is busy it takes typing but does not send', (tester) async {
    await show(tester, onSend: (_) {}, ready: false);
    await tester.enterText(find.byType(TextField), 'next');
    await tester.pump();
    expect(find.text('next'), findsOneWidget);
    expect(button(tester).onPressed, isNull);
  });

  testWidgets('sending shows it busy; without onSend there is no button', (tester) async {
    await show(tester, onSend: (_) {}, sending: true);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await show(tester);
    expect(find.byTooltip('Send'), findsNothing);
    expect(find.byType(TextField), findsOneWidget);
  });
}
