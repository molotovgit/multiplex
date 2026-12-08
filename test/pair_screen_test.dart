import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart' show AnyhowException;
import 'package:flutter_test/flutter_test.dart';
import 'package:multiplex/app/app_scope.dart';
import 'package:multiplex/app/theme.dart';
import 'package:multiplex/companion/pairing_code.dart';
import 'package:multiplex/companion/pairing_flow.dart';
import 'package:multiplex/data/models.dart';
import 'package:multiplex/data/vault_backend.dart';
import 'package:multiplex/data/vault_store.dart';
import 'package:multiplex/sessions/computer_pairing.dart';
import 'package:multiplex/sessions/session_manager.dart';
import 'package:multiplex/src/rust/api/keys.dart';
import 'package:multiplex/src/rust/api/pairing.dart';
import 'package:multiplex/src/rust/api/ssh.dart';
import 'package:multiplex/src/rust/api/ssh_types.dart';
import 'package:multiplex/ui/companion/pair_screen.dart';
import 'package:multiplex/ui/keys/key_tools.dart';

import 'support/pairing_fixtures.dart';

final _now = DateTime.fromMillisecondsSinceEpoch(1000 * 1000, isUtc: true);

class _Keys implements KeyTools {
  int made = 0;

  @override
  Future<KeyPairInfo> generate(KeyKind kind, {required String comment, String? passphrase}) async {
    made++;
    return KeyPairInfo(
      privatePem: 'PHONE PRIVATE',
      publicOpenssh: 'ssh-ed25519 AAAAphone$made $comment',
      fingerprint: 'SHA256:phone',
      algorithm: 'ssh-ed25519',
      comment: comment,
      encrypted: false,
    );
  }

  @override
  Future<KeyPairInfo> inspect(String pem, {String? passphrase}) => throw UnimplementedError();

  @override
  bool isEncrypted(String pem) => false;
}

/// The computer's side of the one-time login.
class _Session implements SshSession {
  _Session(this.reply);

  final ExecOutput reply;
  final commands = <String>[];
  bool closed = false;

  @override
  Future<ExecOutput> exec({required String command, required int maxBytes}) async {
    commands.add(command);
    return reply;
  }

  @override
  Future<void> disconnect() async => closed = true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Answers per address: a session, or a connect error to throw.
class _Network {
  _Network(this.answers);

  final Map<String, Object> answers;
  final tried = <ConnectOptions>[];

  Future<SshSession> connect(ConnectOptions options) async {
    tried.add(options);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final answer = answers[options.host] ?? const ConnectError.timeout();
    if (answer is SshSession) return answer;
    throw answer;
  }
}

/// The full program's pairing, without a computer.
class _Program extends ComputerPairing {
  _Program(super.store, {this.problem});

  final String? problem;
  final paired = <String>[];

  @override
  PairingInfo read(String code) {
    if (problem != null) throw AnyhowException(problem!);
    return const PairingInfo(
      name: 'omarchy',
      user: 'me',
      port: 22,
      addresses: [],
      tailscale: 'omarchy',
      hostKey: 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBEJ7ZXRe2T4TQzQbrr0vFYbJqgcRfzdS+gyYbNe/x3B',
      secondsLeft: 120,
    );
  }

  @override
  Future<Host> pair(String code) async {
    paired.add(code);
    return const Host(id: 'omarchy', label: 'omarchy', address: 'omarchy', computer: true);
  }
}

/// A code the way `multiplex pair` writes one: the same prefix, one-letter fields.
final _programCode = 'MPX1.${base64Url.encode(utf8.encode(jsonEncode({'v': 1, 'id': 'ab12', 'n': 'omarchy', 'u': 'me', 'p': 22, 'h': 'x', 'k': 'y', 'x': 1}))).replaceAll('=', '')}';

ExecOutput _out(String stdout, [String stderr = '']) => ExecOutput(stdout: stdout, stderr: stderr, exitCode: stdout.isEmpty ? 1 : 0, truncated: false);

class _Flow extends PairingFlow {
  _Flow(super.store, _Network network, {this.scanned, this.scanError, _Keys? keys, super.computer})
      : super(connector: network.connect, keys: keys ?? _Keys(), clock: () => _now);

  final String? scanned;
  final Object? scanError;
  int scans = 0;

  @override
  Future<String?> scan() async {
    scans++;
    if (scanError != null) throw scanError!;
    return scanned;
  }
}

void main() {
  late VaultStore store;
  setUp(() async => store = await VaultStore.open(MemoryBackend()));

  final code = encodePairing(pairingFields());

  group('PairingFlow', () {
    test('tries each address, pins the host key, hands over the phone key and saves the computer', () async {
      final session = _Session(_out('paired\n'));
      final network = _Network({'192.168.0.10': const ConnectError.network(host: '192.168.0.10', port: 2222, message: 'no route'), '100.64.0.7': session});
      final keys = _Keys();
      final flow = _Flow(store, network, keys: keys);
      final tried = <String>[];
      final host = await flow.pair(flow.read(code), onTrying: tried.add);

      expect(tried, ['192.168.0.10', '100.64.0.7']);
      for (final options in network.tried) {
        expect(options.trustedHostKeys, [testHostKey]);
        expect(options.credentials.privateKey, testOneTimeKey);
        expect(options.credentials.password, isNull);
        expect(options.username, 'me');
        expect(options.port, 2222);
        expect(options.forwardAgent, isFalse);
      }
      // Only the key itself, no comment, as the finisher's command line.
      expect(session.commands, ['ssh-ed25519 AAAAphone1']);
      expect(session.closed, isTrue);

      expect(host.label, 'desk');
      expect(host.address, '100.64.0.7');
      expect(host.port, 2222);
      expect(host.username, 'me');
      expect(host.authMode, AuthMode.key);
      final key = store.key(host.keyId)!;
      expect(key.name, PairingFlow.phoneKeyName);
      expect(key.publicOpenssh, startsWith('ssh-ed25519 AAAAphone1'));
      expect(store.hosts.single.id, host.id);
      for (final address in ['192.168.0.10', '100.64.0.7']) {
        expect(store.trustedKeysFor(address, 2222), [testHostKey]);
      }

      // Pairing again keeps one phone key and one saved computer.
      final again = await _Flow(store, _Network({'192.168.0.10': _Session(_out('paired'))}), keys: keys).pair(flow.read(code));
      expect(keys.made, 1);
      expect(again.id, host.id);
      expect(again.address, '192.168.0.10');
      expect(store.hosts, hasLength(1));
    });

    test('a computer with another host key is never logged in to', () async {
      final impostor = ConnectError.hostKeyUnknown(
        host: '192.168.0.10',
        port: 2222,
        key: const HostKeyInfo(algorithm: 'ssh-ed25519', fingerprint: 'SHA256:evil', publicKey: 'ssh-ed25519 AAAAevil'),
      );
      final flow = _Flow(store, _Network({'192.168.0.10': impostor}));
      await expectLater(
        flow.pair(flow.read(code)),
        throwsA(isA<PairingFailure>().having((e) => e.message, 'message', contains('not the one that showed the code'))),
      );
      expect(store.hosts, isEmpty);
      expect(store.knownHosts, isEmpty);
    });

    test('a used code and a refusing finisher are explained', () async {
      final used = _Flow(store, _Network({'192.168.0.10': const ConnectError.authFailed(host: '192.168.0.10', tried: ['publickey'], serverAccepts: ['publickey'])}));
      await expectLater(used.pair(used.read(code)), throwsA(isA<PairingFailure>().having((e) => e.message, 'm', contains('no longer accepts'))));

      final session = _Session(_out('', 'pair-finish: this pairing code was already used or has expired\n'));
      final refused = _Flow(store, _Network({'192.168.0.10': session}));
      await expectLater(
        refused.pair(refused.read(code)),
        throwsA(isA<PairingFailure>().having((e) => e.message, 'm', 'desk refused: this pairing code was already used or has expired')),
      );
      expect(session.closed, isTrue);
      expect(store.hosts, isEmpty);
    });

    test('a code from multiplex pair goes to the full pairing, and logs in with nothing itself', () async {
      expect(PairingCode.isProgramCode(_programCode), isTrue);
      expect(PairingCode.isProgramCode(code), isFalse);
      final program = _Program(store);
      final network = _Network({});
      final flow = _Flow(store, network, computer: program);
      final read = flow.read(_programCode);
      expect(read.fromProgram, isTrue);
      expect(read.name, 'omarchy');
      // Reached over Tailscale only: its name stands in for an address.
      expect(read.addresses, ['omarchy']);
      expect(read.expires, _now.add(const Duration(seconds: 120)));

      final tried = <String>[];
      final host = await flow.pair(read, onTrying: tried.add);
      expect(host.computer, isTrue);
      expect(program.paired, [_programCode]);
      expect(tried, ['omarchy']);
      expect(network.tried, isEmpty);
    });

    test("the full pairing's refusal reads as a sentence", () {
      final flow = _Flow(store, _Network({}), computer: _Program(store, problem: 'the pairing code has expired; show a new one on the computer'));
      expect(
        () => flow.read(_programCode),
        throwsA(isA<PairingCodeError>().having((e) => e.message, 'm', 'The pairing code has expired; show a new one on the computer.')),
      );
    });

    test('nothing reachable', () async {
      final flow = _Flow(store, _Network({}));
      await expectLater(flow.pair(flow.read(code)), throwsA(isA<PairingFailure>().having((e) => e.message, 'm', contains('Could not reach desk'))));
    });
  });

  group('PairScreen', () {
    Future<List<Host?>> open(WidgetTester tester, PairingFlow flow) async {
      tester.view.physicalSize = const Size(420, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final sessions = SessionManager(store);
      addTearDown(sessions.dispose);
      final results = <Host?>[];
      await tester.pumpWidget(AppScope(
        vault: store,
        manager: sessions,
        child: MaterialApp(
          theme: AppTheme.build(store.activeTheme),
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () async => results.add(await PairScreen.open(context, flow: flow)),
              child: const Text('start'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('start'));
      await tester.pumpAndSettle();
      return results;
    }

    testWidgets('scan, confirm, pair: returns the saved computer', (tester) async {
      final session = _Session(_out('paired'));
      final results = await open(tester, _Flow(store, _Network({'192.168.0.10': session}), scanned: code));
      await tester.tap(find.text('Scan the code'));
      await tester.pumpAndSettle();
      expect(find.text('Pair with desk (me@192.168.0.10)?'), findsOneWidget);
      expect(find.text('Also tries 100.64.0.7'), findsOneWidget);
      expect(session.commands, isEmpty);

      await tester.tap(find.text('Pair'));
      await tester.pump();
      expect(find.text('Pairing with desk…'), findsOneWidget);
      await tester.pumpAndSettle();
      expect(find.byType(PairScreen), findsNothing);
      expect(results.single!.label, 'desk');
      expect(session.commands, hasLength(1));
    });

    testWidgets('closing the scanner changes nothing', (tester) async {
      final flow = _Flow(store, _Network({}));
      final results = await open(tester, flow);
      await tester.tap(find.text('Scan the code'));
      await tester.pumpAndSettle();
      expect(flow.scans, 1);
      expect(find.text('Scan the code'), findsOneWidget);
      expect(results, isEmpty);
    });

    testWidgets('no scanner on this device: says to paste', (tester) async {
      await open(tester, _Flow(store, _Network({}), scanError: MissingPluginException()));
      await tester.tap(find.text('Scan the code'));
      await tester.pumpAndSettle();
      expect(find.text('Scanning is not available here. Paste the code instead.'), findsOneWidget);
    });

    testWidgets('a pasted code that is not one is explained, and nothing is tried', (tester) async {
      final network = _Network({});
      await open(tester, _Flow(store, network));
      await tester.enterText(find.byType(TextField), 'https://example.com');
      await tester.pump();
      await tester.ensureVisible(find.text('Use this code'));
      await tester.tap(find.text('Use this code'));
      await tester.pumpAndSettle();
      expect(find.text('This is not a Multiplex pairing code.'), findsOneWidget);
      expect(network.tried, isEmpty);
    });

    testWidgets('a pasted code pairs; cancel goes back; a failure is shown', (tester) async {
      final results = await open(tester, _Flow(store, _Network({'192.168.0.10': const ConnectError.authFailed(host: 'x', tried: [], serverAccepts: [])})));
      await tester.enterText(find.byType(TextField), code);
      await tester.pump();
      await tester.ensureVisible(find.text('Use this code'));
      await tester.tap(find.text('Use this code'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.text('Scan the code'), findsOneWidget);

      await tester.ensureVisible(find.text('Use this code'));
      await tester.tap(find.text('Use this code'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Pair'));
      await tester.pumpAndSettle();
      expect(find.textContaining('no longer accepts this code'), findsOneWidget);
      expect(find.text('Scan the code'), findsOneWidget);
      expect(results, isEmpty);
      // The phone key was saved; let the vault write it.
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('an expired code is refused before connecting', (tester) async {
      final network = _Network({});
      await open(tester, _Flow(store, network, scanned: encodePairing(pairingFields(exp: 10))));
      await tester.tap(find.text('Scan the code'));
      await tester.pumpAndSettle();
      expect(find.textContaining('has expired'), findsOneWidget);
      expect(network.tried, isEmpty);
      expect(PairingCodeProblem.values, contains(PairingCodeProblem.expired));
    });
  });
}
