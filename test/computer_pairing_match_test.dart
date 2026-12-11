import 'package:flutter_test/flutter_test.dart';
import 'package:multiplex/data/models.dart';
import 'package:multiplex/sessions/computer_pairing.dart';
import 'package:multiplex/src/rust/api/pairing.dart';

/// Which saved entry a new pairing updates. Two computers can share a name
/// (two Omarchy installs are both "omarchy"), so the host key decides.
void main() {
  const pekka = PairingInfo(
    name: 'omarchy',
    user: 'pekka',
    port: 22,
    addresses: ['192.168.100.66'],
    tailscale: 'omarchy',
    hostKey: 'ssh-ed25519 AAAApekka',
    secondsLeft: 120,
  );
  const pekkaKey = 'SHA256:pekka';

  KnownHost pinned(String host, String fingerprint) =>
      KnownHost(host: host, port: 22, publicKey: 'k', fingerprint: fingerprint, algorithm: 'ssh-ed25519', addedAt: DateTime(2026));

  const amirComputer = Host(id: 'a', label: 'omarchy', address: '192.168.100.81', username: 'amir', computer: true);
  const pekkaServer = Host(id: 'p', label: 'omarchy2', address: '100.103.245.57', username: 'pekka');

  test('another computer with the same name is left alone', () {
    final found = ComputerPairing.savedComputer([amirComputer], [pinned('192.168.100.81', 'SHA256:amir')], pekka, pekkaKey);
    expect(found, isNull);
  });

  test('a saved server with the same host key is the one updated, whatever its name', () {
    final found = ComputerPairing.savedComputer(
      [amirComputer, pekkaServer],
      [pinned('192.168.100.81', 'SHA256:amir'), pinned('100.103.245.57', pekkaKey)],
      pekka,
      pekkaKey,
    );
    expect(found?.id, 'p');
  });

  test('without a pinned key, the same name and user still find it', () {
    const again = Host(id: 'c', label: 'omarchy', address: '192.168.100.66', username: 'pekka', computer: true);
    expect(ComputerPairing.savedComputer([amirComputer, again], const [], pekka, pekkaKey)?.id, 'c');
  });
}
