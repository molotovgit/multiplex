import 'dart:io';

import 'package:multiplex/companion/companion_agent.dart';
import 'package:multiplex/src/rust/api/ssh_types.dart';

/// Whether this computer can stand up [Machine]s: a user-space sshd, git
/// and python3.
bool canRunMachines() =>
    File('/usr/bin/sshd').existsSync() &&
    Process.runSync('sh', ['-c', 'command -v python3 && command -v git && command -v ssh-keygen']).exitCode == 0;

/// A computer: its own sshd on a local port, with its own home folder.
class Machine {
  Machine(this.name, this.port, this.root, this.phoneKey);

  final String name;
  final int port;
  final String root;
  final String phoneKey;
  late final String home = '$root/$name/home';
  Process? _sshd;

  List<String> get _ssh => [
    '-p',
    '$port',
    '-i',
    phoneKey,
    '-o',
    'BatchMode=yes',
    '-o',
    'StrictHostKeyChecking=no',
    '-o',
    'UserKnownHostsFile=/dev/null',
    '-o',
    'LogLevel=ERROR',
    '${Platform.environment['USER']}@127.0.0.1',
  ];

  Future<void> start() async {
    await Directory('$home/.ssh').create(recursive: true);
    File('$home/.ssh/authorized_keys').writeAsStringSync(File('$phoneKey.pub').readAsStringSync());
    await Process.run('ssh-keygen', ['-q', '-t', 'ed25519', '-N', '', '-f', '$root/$name/hostkey']);
    File('$root/$name/sshd_config').writeAsStringSync('''
Port $port
ListenAddress 127.0.0.1
HostKey $root/$name/hostkey
PidFile $root/$name/sshd.pid
AuthorizedKeysFile $home/.ssh/authorized_keys
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
StrictModes no
SetEnv HOME=$home
Subsystem sftp internal-sftp
''');
    _sshd = await Process.start('/usr/bin/sshd', ['-D', '-f', '$root/$name/sshd_config', '-E', '$root/$name/log']);
    for (var i = 0; i < 50; i++) {
      if ((await run('true')).exitCode == 0) return;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    throw StateError('sshd for $name did not start: ${File('$root/$name/log').readAsStringSync()}');
  }

  void stop() => _sshd?.kill();

  /// What the app's SSH exec does.
  Future<ExecOutput> run(String command) async {
    final r = await Process.run('ssh', [..._ssh, command]);
    return ExecOutput(stdout: r.stdout as String, stderr: r.stderr as String, exitCode: r.exitCode, truncated: false);
  }

  /// Runs [command] with [input] on its standard input, as Claude Code
  /// does when it calls a hook.
  Future<ExecOutput> runWithInput(String command, String input) async {
    final p = await Process.start('ssh', [..._ssh, command]);
    p.stdin.write(input);
    await p.stdin.close();
    final out = p.stdout.transform(const SystemEncoding().decoder).join();
    final err = p.stderr.transform(const SystemEncoding().decoder).join();
    return ExecOutput(stdout: await out, stderr: await err, exitCode: await p.exitCode, truncated: false);
  }

  /// What the app's SFTP secret writer does: a user-only file, renamed in.
  Future<void> writeSecret(String path, String text) async {
    final p = await Process.start('ssh', [
      ..._ssh,
      'umask 077 && mkdir -p "\$(dirname "\$HOME/$path")" && cat > "\$HOME/$path.part" && mv "\$HOME/$path.part" "\$HOME/$path"',
    ]);
    p.stdin.write(text);
    await p.stdin.close();
    if (await p.exitCode != 0) throw StateError('could not write $path on $name');
  }

  CompanionAgent agent(String script) => CompanionAgent(run, script: script, writeSecret: writeSecret);

  String projectDir(String folder) =>
      '$home/.claude/projects/${'$home/$folder'.replaceAll(RegExp('[^A-Za-z0-9]'), '-')}';
}
