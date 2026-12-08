import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:multiplex/companion/pairing_code.dart';

import 'support/pairing_fixtures.dart';

void main() {
  final now = DateTime.fromMillisecondsSinceEpoch(1000 * 1000, isUtc: true);

  PairingCodeProblem? problem(String text) {
    try {
      PairingCode.decode(text, now: now);
      return null;
    } on PairingCodeError catch (e) {
      return e.problem;
    }
  }

  test('a valid code reads back every field', () {
    final code = PairingCode.decode('  ${encodePairing(pairingFields())}\n', now: now);
    expect(code.id, '0123456789abcdef0123456789abcdef');
    expect(code.name, 'desk');
    expect(code.user, 'me');
    expect(code.addresses, ['192.168.0.10', '100.64.0.7']);
    expect(code.port, 2222);
    expect(code.hostKey, testHostKey);
    expect(code.privateKey, endsWith('-----END OPENSSH PRIVATE KEY-----\n'));
    expect(code.expires, DateTime.fromMillisecondsSinceEpoch(1200 * 1000, isUtc: true));
    expect(code.timeLeft(now), const Duration(seconds: 200));
    expect(code.hostKeyFingerprint, startsWith('SHA256:'));
    expect(code.hostKeyFingerprint, isNot(contains('=')));
  });

  test('the code pair.sh makes (base64url without padding) is read', () {
    // As `base64 | tr -d '\n=' | tr '+/' '-_'` writes it.
    final json = jsonEncode(pairingFields(name: 'omarchy?'.replaceAll('?', '')));
    final text = 'MPX1.${base64.encode(utf8.encode(json)).replaceAll('=', '').replaceAll('+', '-').replaceAll('/', '_')}';
    expect(PairingCode.decode(text, now: now).name, 'omarchy');
  });

  test('expired', () {
    expect(problem(encodePairing(pairingFields(exp: 999))), PairingCodeProblem.expired);
    expect(problem(encodePairing(pairingFields(exp: 1000))), isNull);
  });

  test('foreign', () {
    for (final text in ['', 'https://example.com', 'ssh-ed25519 AAAA', 'mpx1.abc', 'WIFI:S:home;;']) {
      expect(problem(text), PairingCodeProblem.notACode, reason: text);
    }
  });

  test('too new', () {
    expect(problem('MPX2.abc'), PairingCodeProblem.tooNew);
    expect(problem(encodePairing(pairingFields(v: 2))), PairingCodeProblem.tooNew);
  });

  test('damaged', () {
    final good = encodePairing(pairingFields());
    for (final text in [
      'MPX1.',
      'MPX1.!!!!',
      'MPX1.a b',
      good.substring(0, good.length - 9),
      'MPX1.${base64Url.encode(utf8.encode('[1,2]'))}',
      'MPX1.${base64Url.encode(utf8.encode('not json'))}',
      'MPX1.${'A' * 5000}',
      encodePairing(pairingFields()..remove('key')),
      encodePairing(pairingFields()..['port'] = '22'),
      encodePairing(pairingFields()..['exp'] = 1200.5),
      encodePairing(pairingFields()..['addresses'] = ['10.0.0.1', 7]),
      encodePairing(pairingFields()..['v'] = '1'),
    ]) {
      expect(problem(text), PairingCodeProblem.damaged, reason: text);
    }
  });

  test('bad fields', () {
    final bad = <Map<String, Object?>>[
      pairingFields()..['id'] = 'xyz',
      pairingFields()..['id'] = '0123',
      pairingFields()..['user'] = 'me; rm -rf ~',
      pairingFields()..['user'] = '',
      pairingFields()..['name'] = 'desk\nevil',
      pairingFields()..['name'] = r'$(reboot)',
      pairingFields()..['port'] = 0,
      pairingFields()..['port'] = 70000,
      pairingFields()..['addresses'] = <String>[],
      pairingFields()..['addresses'] = ['host -oProxyCommand=sh'],
      pairingFields()..['addresses'] = List.filled(9, '10.0.0.1'),
      pairingFields()..['hostKey'] = 'ssh-rsa AAAAB3NzaC1yc2E=',
      pairingFields()..['hostKey'] = 'ssh-ed25519 AAAA',
      pairingFields()..['hostKey'] = '$testHostKey\nssh-ed25519 AAAA',
      pairingFields()..['key'] = 'short',
      pairingFields()..['key'] = '-----BEGIN OPENSSH PRIVATE KEY-----\nab;cd\n-----END OPENSSH PRIVATE KEY-----\n',
    ];
    for (final fields in bad) {
      expect(problem(encodePairing(fields)), PairingCodeProblem.invalid, reason: '$fields');
    }
  });

  test('ed25519 host key lines are checked byte by byte', () {
    expect(PairingCode.ed25519KeyBytes(testHostKey), hasLength(32));
    expect(PairingCode.ed25519KeyBytes('$testHostKey comment'), hasLength(32));
    expect(PairingCode.ed25519KeyBytes('ssh-ed25519 ${base64.encode(List.filled(51, 0))}'), isNull);
    expect(PairingCode.ed25519KeyBytes('restrict $testHostKey'), isNull);
  });
}
