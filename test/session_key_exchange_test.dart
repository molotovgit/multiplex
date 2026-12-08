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
import 'package:multiplex/ui/sessions/sessions_screen.dart';

import 'split_terminal_features_test.dart' show TestSessions, UpSsh;

SessionInfo _info(String kex, {required bool postQuantum}) => SessionInfo(
      host: 'web',
      port: 22,
      username: 'root',
      hostKey: const HostKeyInfo(algorithm: 'ssh-ed25519', fingerprint: 'SHA256:test', publicKey: 'ssh-ed25519 AAAA test'),
      kex: kex,
      postQuantum: postQuantum,
    );

class _KexSsh extends UpSsh {
  _KexSsh(this._info);

  final SessionInfo _info;

  @override
  SessionInfo info() => _info;
}

Future<void> _show(WidgetTester tester, SessionInfo info) async {
  final store = await VaultStore.open(MemoryBackend());
  final sessions = TestSessions(store);
  sessions.added.add(LiveSession(id: 's', host: const Host(id: 'h', label: 'Web', address: 'web'), ssh: _KexSsh(info)));
  addTearDown(sessions.dispose);
  await tester.pumpWidget(AppScope(
    vault: store,
    manager: sessions,
    child: MaterialApp(theme: AppTheme.build(BuiltInThemes.matteBlack), home: const SessionsScreen()),
  ));
  await tester.pump();
}

void main() {
  test('the label names the algorithm and marks post-quantum ones', () {
    expect(keyExchangeLabel(_info('mlkem768x25519-sha256', postQuantum: true)), 'Key exchange: mlkem768x25519-sha256 · post-quantum');
    expect(keyExchangeLabel(_info('curve25519-sha256', postQuantum: false)), 'Key exchange: curve25519-sha256');
    expect(keyExchangeLabel(_info('', postQuantum: false)), isNull);
  });

  testWidgets('the session card shows the post-quantum key exchange', (tester) async {
    await _show(tester, _info('mlkem768x25519-sha256', postQuantum: true));
    expect(find.text('Key exchange: mlkem768x25519-sha256 · post-quantum'), findsOneWidget);
  });

  testWidgets('a classic key exchange is shown quietly, without a warning', (tester) async {
    await _show(tester, _info('curve25519-sha256', postQuantum: false));
    expect(find.text('Key exchange: curve25519-sha256'), findsOneWidget);
    expect(find.textContaining('post-quantum'), findsNothing);
  });
}
