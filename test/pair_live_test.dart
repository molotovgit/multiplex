@TestOn('linux')
library;

// Pairing end to end without a phone: the real companion/pair.sh on a
// user-space sshd, its code read by the app's PairingFlow, and the login
// done by the OpenSSH client standing in for the app's SSH core (same exec
// request, same pinned host key).

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:multiplex/companion/pairing_flow.dart';
import 'package:multiplex/data/vault_backend.dart';
import 'package:multiplex/data/vault_store.dart';
import 'package:multiplex/src/rust/api/keys.dart';
import 'package:multiplex/src/rust/api/ssh.dart';
import 'package:multiplex/src/rust/api/ssh_types.dart';
import 'package:multiplex/ui/keys/key_tools.dart';

import 'support/machine.dart';

/// Real keys from ssh-keygen.
class _Keygen implements KeyTools {
  _Keygen(this.dir);

  final String dir;

  @override
  Future<KeyPairInfo> generate(KeyKind kind, {required String comment, String? passphrase}) async {
    final path = '$dir/phone';
    await Process.run('ssh-keygen', ['-q', '-t', 'ed25519', '-N', '', '-C', comment, '-f', path]);
    return KeyPairInfo(
      privatePem: File(path).readAsStringSync(),
      publicOpenssh: File('$path.pub').readAsStringSync().trim(),
      fingerprint: 'SHA256:test',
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

/// The OpenSSH client as the app's session: key and pinned host keys from
/// the [ConnectOptions], one exec per command.
class _CliSession implements SshSession {
  _CliSession(this.options, this.dir);

  final ConnectOptions options;
  final String dir;

  @override
  Future<ExecOutput> exec({required String command, required int maxBytes}) async {
    final key = File('$dir/onetime')..writeAsStringSync(options.credentials.privateKey!);
    await Process.run('chmod', ['600', key.path]);
    File('$dir/known_hosts').writeAsStringSync(options.trustedHostKeys.map((k) => '[${options.host}]:${options.port} $k\n').join());
    final r = await Process.run('ssh', [
      '-p', '${options.port}', '-i', key.path, '-o', 'BatchMode=yes', '-o', 'IdentitiesOnly=yes', //
      '-o', 'StrictHostKeyChecking=yes', '-o', 'UserKnownHostsFile=$dir/known_hosts', '-o', 'LogLevel=ERROR',
      '-T', '${options.username}@${options.host}', command,
    ]);
    return ExecOutput(stdout: r.stdout as String, stderr: r.stderr as String, exitCode: r.exitCode, truncated: false);
  }

  @override
  Future<void> disconnect() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('pair.sh code -> PairingFlow -> the phone key logs in, the code is spent', () async {
    final root = await Directory.systemTemp.createTemp('mx-pair-live');
    addTearDown(() => root.delete(recursive: true));
    final admin = '${root.path}/admin';
    await Process.run('ssh-keygen', ['-q', '-t', 'ed25519', '-N', '', '-f', admin]);
    final desk = Machine('desk', 30000 + pid % 20000 + 11, root.path, admin);
    await desk.start();
    addTearDown(desk.stop);

    final pair = await Process.start('sh', ['companion/pair.sh'], environment: {
      'MULTIPLEX_AUTHORIZED_KEYS': '${desk.home}/.ssh/authorized_keys',
      'MULTIPLEX_HOST_KEY': '${root.path}/desk/hostkey.pub',
      'MULTIPLEX_PAIR_FINISH': '${root.path}/desk/pair-finish',
      // The first address does not answer; the flow moves on.
      'MULTIPLEX_PAIR_ADDRESSES': '127.0.0.2 127.0.0.1',
      'MULTIPLEX_SSH_PORT': '${desk.port}',
      // The script's own code, even where the full program is installed.
      'MULTIPLEX_PAIR_PLAIN': '1',
    });
    addTearDown(pair.kill);
    final lines = pair.stdout.transform(utf8.decoder).transform(const LineSplitter()).asBroadcastStream();
    final code = await lines.firstWhere((l) => l.startsWith('MPX1.')).timeout(const Duration(seconds: 20));

    final store = await VaultStore.open(MemoryBackend());
    final flow = PairingFlow(
      store,
      keys: _Keygen(root.path),
      connector: (options) async {
        // Refused or not: what the core reports as a network error.
        try {
          (await Socket.connect(options.host, options.port, timeout: const Duration(seconds: 2))).destroy();
        } on SocketException catch (e) {
          throw ConnectError.network(host: options.host, port: options.port, message: e.message);
        }
        return _CliSession(options, root.path);
      },
    );
    final parsed = flow.read(code);
    expect(parsed.hostKey, File('${root.path}/desk/hostkey.pub').readAsStringSync().split(' ').take(2).join(' '));
    final tried = <String>[];
    final host = await flow.pair(parsed, onTrying: tried.add);

    expect(tried, ['127.0.0.2', '127.0.0.1']);
    expect(host.address, '127.0.0.1');
    expect(host.port, desk.port);
    expect(await pair.exitCode.timeout(const Duration(seconds: 10)), 0);
    final keys = File('${desk.home}/.ssh/authorized_keys').readAsStringSync();
    expect(keys, isNot(contains('multiplex-pair-')));
    expect(keys, contains(store.key(host.keyId)!.publicOpenssh.split(' ')[1]));

    // The phone's own key now logs in, the host key is the pinned one.
    final ok = await Machine('desk', desk.port, root.path, '${root.path}/phone').run('echo logged-in');
    expect(ok.stdout.trim(), 'logged-in');
    // The one-time key is spent.
    final again = await _CliSession(
      ConnectOptions(
        host: '127.0.0.1',
        port: desk.port,
        username: host.username,
        credentials: Credentials(privateKey: parsed.privateKey),
        trustedHostKeys: [parsed.hostKey],
        keepaliveSecs: 0,
        connectTimeoutSecs: 5,
        forwardAgent: false,
        viaTailscale: false,
      ),
      root.path,
    ).exec(command: 'ssh-ed25519 AAAA', maxBytes: 1000);
    expect(again.exitCode, 255);
  }, skip: !canRunMachines(), timeout: const Timeout(Duration(minutes: 2)));
}
