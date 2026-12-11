// The companion on a real Android device or emulator: the whole app, its
// native SSH, and the system fingerprint prompt. Two computers run sshd with
// the phone's key: one keeps the sessions hub, the other plays the Omarchy
// desktop. Run by tool/companion_device_test.sh, which starts them and
// touches the emulator's fingerprint sensor when the prompt is up.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:multiplex/app/multiplex_app.dart';
import 'package:multiplex/companion/companion_agent.dart';
import 'package:multiplex/companion/companion_service.dart';
import 'package:multiplex/companion/companion_settings.dart';
import 'package:multiplex/data/models.dart';
import 'package:multiplex/data/vault_backend.dart';
import 'package:multiplex/data/vault_store.dart';
import 'package:multiplex/sessions/session_manager.dart';
import 'package:multiplex/src/rust/api/keys.dart';
import 'package:multiplex/src/rust/frb_generated.dart';

const _address = String.fromEnvironment('MX_ADDRESS');
const _user = String.fromEnvironment('MX_USER');
const _hubPort = int.fromEnvironment('MX_HUB_PORT');
const _desktopPort = int.fromEnvironment('MX_DESKTOP_PORT');
const _phoneKey = String.fromEnvironment('MX_KEY');
const _pairCode = String.fromEnvironment('MX_PAIR_CODE');
const _rootPassword = 'correct horse battery';

/// Every text on screen, for a failure message.
String _screen() => find
    .byType(Text)
    .evaluate()
    .map((e) => (e.widget as Text).data ?? (e.widget as Text).textSpan?.toPlainText() ?? '')
    .where((t) => t.isNotEmpty)
    .join(' | ');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  /// Trusts a first-seen server on the way, as the owner would.
  Future<void> trustNewServer(WidgetTester tester) async {
    final trust = find.text('Trust and connect');
    if (trust.evaluate().isEmpty) return;
    await tester.ensureVisible(trust);
    await tester.pumpAndSettle();
    // It may have been the page closing after an earlier tap.
    if (trust.hitTestable().evaluate().isNotEmpty) await tester.tap(trust);
  }

  Future<void> until(WidgetTester tester, Finder finder, {int seconds = 60}) async {
    final end = DateTime.now().add(Duration(seconds: seconds));
    while (finder.evaluate().isEmpty) {
      if (DateTime.now().isAfter(end)) fail('timed out waiting for $finder; on screen: ${_screen()}');
      await trustNewServer(tester);
      await tester.pump(const Duration(milliseconds: 250));
    }
  }

  /// Taps [label] once it shows, trusting host keys on the way.
  Future<void> tapWhenShown(WidgetTester tester, String label, {int seconds = 60}) async {
    final end = DateTime.now().add(Duration(seconds: seconds));
    while (find.text(label).evaluate().isEmpty) {
      if (DateTime.now().isAfter(end)) fail('timed out waiting for "$label"; on screen: ${_screen()}');
      await trustNewServer(tester);
      await tester.pump(const Duration(milliseconds: 250));
    }
    // Let sheets and pages finish sliding in, so the tap lands on the button.
    await tester.pump(const Duration(milliseconds: 800));
    if (find.text(label).evaluate().isEmpty) fail('"$label" went away; on screen: ${_screen()}');
    await tester.ensureVisible(find.text(label).last);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text(label).last.hitTestable(), findsOneWidget, reason: '"$label" is covered; on screen: ${_screen()}');
    await tester.tap(find.text(label).last);
    await tester.pump();
  }

  testWidgets('first run, a companion computer, and root by fingerprint', (tester) async {
    expect(_address, isNotEmpty, reason: 'run with tool/companion_device_test.sh');
    await RustLib.init();
    final store = await VaultStore.open(MemoryBackend());
    final pem = utf8.decode(base64.decode(_phoneKey));
    final info = await inspectPrivateKey(pem: pem);
    store.saveKey(
      StoredKey(
        id: 'phone',
        name: 'phone',
        privatePem: pem,
        publicOpenssh: info.publicOpenssh,
        fingerprint: info.fingerprint,
        algorithm: info.algorithm,
        createdAt: DateTime.now(),
      ),
    );
    for (final (id, label, port) in [('hub', 'memory-hub', _hubPort)]) {
      store.saveHost(
        Host(
          id: id,
          label: label,
          address: _address,
          port: port,
          username: _user,
          authMode: AuthMode.key,
          keyId: 'phone',
        ),
      );
    }
    final sessions = SessionManager(store);
    final companion = CompanionService(store, sessions);
    await tester.pumpWidget(MultiplexApp(store: store, sessions: sessions, companion: companion));

    // First open: the AI memory (Hindsight). No server here, so not now;
    // then where the sessions are kept, from the AI tab's steps.
    await until(tester, find.text('One memory for all your AIs'));
    await tapWhenShown(tester, 'Not now');
    await until(tester, find.text('Continue work across computers').hitTestable());
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue work across computers').hitTestable().first);
    await until(tester, find.text('Carry on from any computer'));
    await tapWhenShown(tester, 'Your server');
    await tester.tap(find.byType(DropdownButtonFormField<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('memory-hub').last);
    await tester.pumpAndSettle();
    await tapWhenShown(tester, 'Prepare server');
    await until(tester, find.textContaining('The server is ready'), seconds: 90);
    await tapWhenShown(tester, 'Done');
    expect(store.companion.hub, SessionsHub.vps);
    expect(store.companion.onboarded, isTrue);

    // A first run lands on the AI tab. The desktop is added by its pairing
    // code (typed: an emulator has no camera), then becomes a companion.
    // Wait for the sessions setup to finish closing: until then the tab sits
    // under it and a tap there would be lost with the page.
    await until(tester, find.text('Add a computer').hitTestable());
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add a computer').hitTestable().first);
    await tester.pumpAndSettle();
    await tapWhenShown(tester, 'Scan the computer\'s QR code');
    await until(tester, find.text('Pairing code'));
    await tester.enterText(find.byType(TextField).last, _pairCode);
    // Close the keyboard, as the owner would, and bring the button into view:
    // the list builds only what fits on screen.
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    await tester.dragUntilVisible(find.text('Use this code'), find.byType(ListView).first, const Offset(0, -200));
    await tapWhenShown(tester, 'Use this code');
    await until(tester, find.textContaining('Pair with omarchy'));
    await tapWhenShown(tester, 'Pair');
    await tapWhenShown(tester, 'Set up', seconds: 90);
    await until(tester, find.text('Companion is on'), seconds: 120);
    final deskId = store.hosts.singleWhere((h) => h.port == _desktopPort).id;
    expect(store.companion.isMachine(deskId), isTrue);

    final desk = sessions.sessionFor(deskId)!;
    Future<String> onDesk(String command) async =>
        (await desk.ssh.exec(command: command, maxBytes: 1 << 16)).stdout.trim();
    final status = jsonDecode(await onDesk('${CompanionAgent.program} status')) as Map<String, dynamic>;
    expect(status['hooks'], isTrue);
    expect(status['last_error'], isEmpty);
    // The desktop's first sessions sync reached the hub server.
    final hub = sessions.sessionFor('hub')!;
    final log = await hub.ssh.exec(
      command: 'git --git-dir "\$HOME/multiplex-memory.git" log --format=%s',
      maxBytes: 1 << 16,
    );
    expect(log.stdout, contains('Sessions from omarchy'));

    // Root by fingerprint: the owner saves the root password once.
    await tapWhenShown(tester, 'Root by fingerprint');
    await until(tester, find.textContaining('Root password for'));
    await tester.enterText(find.byType(TextField).last, _rootPassword);
    await tester.tap(find.text('Save'));
    await until(tester, find.text('On: sudo asks this phone while it is connected'), seconds: 90);
    expect(store.companion.rootPasswords, contains(deskId));

    // The phone keeps polling the desktop, so the desktop sees it watching.
    final watchStart = DateTime.now();
    var age = 999;
    while (age > 5 && DateTime.now().difference(watchStart).inSeconds < 120) {
      await tester.pump(const Duration(seconds: 1));
      age =
          int.tryParse(
            await onDesk('echo \$(( \$(date +%s) - \$(stat -c %Y "\$HOME/.local/state/multiplex/phone.seen") ))'),
          ) ??
          999;
    }
    debugPrint('phone heartbeat fresh after ${DateTime.now().difference(watchStart).inSeconds}s (age ${age}s)');
    expect(age, lessThanOrEqualTo(5), reason: 'the phone stopped polling the desktop');

    // sudo on the desktop asks the phone; the fingerprint lets the password go.
    await onDesk('(${CompanionAgent.program} askpass "[sudo] password: " > "\$HOME/askpass.out" 2>&1 &)');
    try {
      await tapWhenShown(tester, 'Your AI needs you', seconds: 60);
    } on TestFailure {
      final why = await onDesk(
        'cat "\$HOME/askpass.out"; ls -la --time-style=+%s "\$HOME/.local/state/multiplex"; date +%s; '
        'cat "\$HOME/.config/multiplex/config.json"',
      );
      fail('no root request on the phone. On the desktop:\n$why');
    }
    await tapWhenShown(tester, 'Approve');
    var answer = '';
    final end = DateTime.now().add(const Duration(minutes: 3));
    while (answer.isEmpty && DateTime.now().isBefore(end)) {
      await tester.pump(const Duration(seconds: 1));
      answer = await onDesk('cat "\$HOME/askpass.out" 2>/dev/null');
    }
    expect(answer, _rootPassword, reason: 'on screen: ${_screen()}');
  });
}
