import 'package:flutter_test/flutter_test.dart';
import 'package:multiplex/data/models.dart';
import 'package:multiplex/data/vault_backend.dart';
import 'package:multiplex/data/vault_store.dart';
import 'package:multiplex/sessions/connect_flow.dart';
import 'package:multiplex/sessions/shell_launch.dart';
import 'package:multiplex/src/rust/api/ssh_types.dart';

import 'security/fakes.dart';

void main() {
  late VaultStore store;
  setUp(() async {
    store = await VaultStore.open(MemoryBackend());
    store.saveHost(const Host(id: 'j', label: 'Jump', address: 'jump.example', username: 'u', password: 'pw'));
    store.saveHost(const Host(id: 't', label: 'Desk', address: 'omarchy', username: 'me', password: 'pw', viaTailscale: true, jumpHostId: 'j'));
  });

  test('a Tailscale host waits for Tailscale, then connects through it without a jump host', () async {
    var asked = 0;
    final connector = FakeConnector();
    final flow = ConnectFlow(store, const SilentPrompter(), unlock: FakeUnlock(), connector: connector.call, tailscaleReady: () async => asked++);
    await expectLater(flow.connect(store.host('t')!), throwsA(isA<ConnectFailure>()));
    expect(asked, 1);
    expect(connector.attempts.single.viaTailscale, isTrue);
    expect(connector.attempts.single.host, 'omarchy');
    expect(connector.attempts.single.jump, isNull);
  });

  test('when Tailscale is not signed in, the user is told what to do and nothing connects', () async {
    final connector = FakeConnector();
    final flow = ConnectFlow(
      store,
      const SilentPrompter(),
      unlock: FakeUnlock(),
      connector: connector.call,
      tailscaleReady: () async => throw const ConnectFailure('Sign in to Tailscale first', 'Settings, Tailscale'),
    );
    await expectLater(flow.connect(store.host('t')!), throwsA(isA<ConnectFailure>().having((f) => f.title, 'title', contains('Tailscale'))));
    expect(connector.attempts, isEmpty);
  });

  test('other hosts never touch Tailscale', () async {
    final connector = FakeConnector();
    final flow = ConnectFlow(store, const SilentPrompter(), unlock: FakeUnlock(), connector: connector.call, tailscaleReady: () async => fail('not a Tailscale host'));
    await expectLater(flow.connect(store.host('j')!), throwsA(isA<ConnectFailure>()));
    expect(connector.attempts.single.viaTailscale, isFalse);
  });

  group('a paired computer has two routes', () {
    const desk = Host(id: 'c', label: 'Desk', address: '192.168.0.10', username: 'me', password: 'pw', computer: true, tailscaleName: 'desk');

    test('Tailscale first when it is usable, then the home network', () async {
      store.saveHost(desk);
      final connector = FakeConnector();
      final flow = ConnectFlow(store, const SilentPrompter(), unlock: FakeUnlock(), connector: connector.call, tailscaleReady: () async {}, tailscaleUsable: () async => true);
      await expectLater(flow.connect(desk), throwsA(isA<ConnectFailure>()));
      expect(connector.attempts.map((o) => '${o.host} ${o.viaTailscale}'), ['desk true', '192.168.0.10 false']);
    });

    test("without the app's own Tailscale: the home network, then the Tailscale name over the phone's network", () async {
      // The Tailscale app (a VPN on the phone) makes the name reachable
      // without the app's own node.
      store.saveHost(desk);
      final connector = FakeConnector([
        const ConnectError.network(host: '192.168.0.10', port: 22, message: 'unreachable'),
        const ConnectError.network(host: 'desk', port: 22, message: 'no such name'),
      ]);
      final flow = ConnectFlow(store, const SilentPrompter(), unlock: FakeUnlock(), connector: connector.call, tailscaleUsable: () async => false);
      // When both fail, the home network's reason is the one shown.
      await expectLater(flow.connect(desk), throwsA(isA<ConnectFailure>().having((f) => f.title, 'title', contains('192.168.0.10'))));
      expect(connector.attempts.map((o) => '${o.host} ${o.viaTailscale}'), ['192.168.0.10 false', 'desk false']);
    });

    test('the pairing fields survive a save and load', () {
      final back = Host.fromJson(desk.copyWith(mac: () => 'aa:bb:cc:dd:ee:ff').toJson());
      expect((back.computer, back.tailscaleName, back.mac), (true, 'desk', 'aa:bb:cc:dd:ee:ff'));
    });
  });

  test('the setting survives a save and load', () {
    expect(Host.fromJson(store.host('t')!.toJson()).viaTailscale, isTrue);
    expect(Host.fromJson(const Host(id: 'x', label: '', address: 'a').toJson()).viaTailscale, isFalse);
  });
}
