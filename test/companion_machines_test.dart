@TestOn('linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:multiplex/companion/companion_agent.dart';
import 'package:multiplex/companion/companion_settings.dart';
import 'package:multiplex/data/models.dart';
import 'package:multiplex/src/rust/api/ssh_types.dart';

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

  /// What the app's SFTP secret writer does: a user-only file, renamed in.
  Future<void> writeSecret(String path, String text) async {
    final p = await Process.start('ssh', [
      ..._ssh,
      'umask 077 && mkdir -p "\$(dirname "\$HOME/$path")" && cat > "\$HOME/$path.part" && mv "\$HOME/$path.part" "\$HOME/$path"',
    ]);
    p.stdin.write(text);
    await p.stdin.close();
    expect(await p.exitCode, 0);
  }

  CompanionAgent agent(String script) => CompanionAgent(run, script: script, writeSecret: writeSecret);

  String projectDir(String folder) =>
      '$home/.claude/projects/${'$home/$folder'.replaceAll(RegExp('[^A-Za-z0-9]'), '-')}';
}

void main() {
  final ok =
      File('/usr/bin/sshd').existsSync() &&
      Process.runSync('sh', ['-c', 'command -v python3 && command -v git && command -v ssh-keygen']).exitCode == 0;
  late Directory root;
  late List<Machine> machines;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('mx-machines');
    final phoneKey = '${root.path}/phone';
    await Process.run('ssh-keygen', ['-q', '-t', 'ed25519', '-N', '', '-f', phoneKey]);
    final base = 30000 + pid % 20000;
    machines = [
      for (final (i, name) in ['vps', 'laptop', 'omarchy'].indexed) Machine(name, base + i, root.path, phoneKey),
    ];
    for (final m in machines) {
      await m.start();
    }
  });

  tearDownAll(() async {
    for (final m in machines) {
      m.stop();
    }
    await root.delete(recursive: true);
  });

  test(
    'memory and sessions travel between computers through a server hub',
    () async {
      final [vps, laptop, omarchy] = machines;
      final script = File('companion/agent/multiplex_agent.py').readAsStringSync();

      // The phone makes the sync key and prepares the hub on the VPS.
      final keyFile = '${root.path}/sync';
      await Process.run('ssh-keygen', ['-q', '-t', 'ed25519', '-N', '', '-C', 'multiplex-memory', '-f', keyFile]);
      final privatePem = File(keyFile).readAsStringSync();
      final publicKey = File('$keyFile.pub').readAsStringSync().trim();
      final hubAgent = vps.agent(script);
      await hubAgent.install();
      var settings = const CompanionSettings(hub: MemoryHub.vps, hubHostId: 'vps');
      await hubAgent.hubInit(settings.hubPath, publicKey);
      final hubHost = Host(
        id: 'vps',
        label: 'vps',
        address: '127.0.0.1',
        port: vps.port,
        username: Platform.environment['USER']!,
      );
      final remote = settings.remoteUrl(hubHost)!;

      // The sync key can use git on the hub, and nothing else.
      final shell = await Process.run('ssh', [
        '-p',
        '${vps.port}',
        '-i',
        keyFile,
        '-o',
        'BatchMode=yes',
        '-o',
        'StrictHostKeyChecking=no',
        '-o',
        'UserKnownHostsFile=/dev/null',
        '-o',
        'LogLevel=ERROR',
        '${hubHost.username}@127.0.0.1',
        'echo pwned',
      ]);
      expect(shell.stdout, isNot(contains('pwned')));

      Future<Map<String, dynamic>> enroll(Machine m) async {
        final a = m.agent(script);
        await a.install();
        await a.storeKey(privatePem);
        return a.setup(machine: m.name, settings: settings, remote: remote, hasKey: true, root: false);
      }

      // Laptop: Claude has memory and a session there.
      await Directory('${laptop.home}/.claude').create(recursive: true);
      File('${laptop.home}/.claude/CLAUDE.md').writeAsStringSync('# rules\nbe brief\n');
      final proj = laptop.projectDir('Work/app');
      await Directory('$proj/memory').create(recursive: true);
      File('$proj/memory/MEMORY.md').writeAsStringSync('- [Login bug](login.md) — fixed in auth.ts\n');
      const sid = '5f2a9c1e-1111-2222-3333-444455556666';
      File('$proj/$sid.jsonl').writeAsStringSync(
        '${jsonEncode({
          'type': 'user',
          'cwd': '${laptop.home}/Work/app',
          'gitBranch': 'feat/login',
          'sessionId': sid,
          'message': {'role': 'user', 'content': 'fix the login bug'},
        })}\n',
      );
      final first = await enroll(laptop);
      expect(first['ok'], isTrue, reason: '$first');
      final hubHasIt = await vps.run('git --git-dir "\$HOME/multiplex-memory.git" show main:claude/CLAUDE.md');
      expect(hubHasIt.stdout, '# rules\nbe brief\n');
      // The key is private on the computer.
      expect((await laptop.run(r'stat -c %a "$HOME/.config/multiplex/hub_key"')).stdout.trim(), '600');

      // Omarchy joins: it gets the memory, under its own home folder.
      final second = await enroll(omarchy);
      expect(second['ok'], isTrue, reason: '$second');
      expect(File('${omarchy.home}/.claude/CLAUDE.md').readAsStringSync(), '# rules\nbe brief\n');
      expect(File('${omarchy.projectDir('Work/app')}/memory/MEMORY.md').existsSync(), isTrue);

      // Work continues on Omarchy: the laptop's session is offered and prepared.
      final oa = omarchy.agent(script);
      final sessions = await oa.sessions();
      expect(sessions.map((s) => s.id), contains(sid));
      expect(sessions.firstWhere((s) => s.id == sid).machine, 'laptop');
      final command = await oa.prepareSession(sid);
      expect(command, endsWith('claude --resume $sid'));
      expect(command, contains('${omarchy.home}/Work/app'));
      expect(File('${omarchy.projectDir('Work/app')}/$sid.jsonl').existsSync(), isTrue);

      // Memory learned on Omarchy reaches the laptop.
      File('${omarchy.home}/.claude/CLAUDE.md').writeAsStringSync('# rules\nbe brief\nuse pnpm\n');
      expect((await oa.sync())['ok'], isTrue);
      final la = laptop.agent(script);
      expect((await la.sync())['ok'], isTrue);
      expect(File('${laptop.home}/.claude/CLAUDE.md').readAsStringSync(), contains('use pnpm'));

      // Sync turned off on Omarchy: it keeps its memory and stops following.
      settings = settings.copyWith(memorySync: false);
      await oa.setup(machine: 'omarchy', settings: settings, remote: remote, hasKey: true, root: false);
      File('${laptop.home}/.claude/CLAUDE.md').writeAsStringSync('# rules\nchanged on laptop\n');
      await la.sync();
      expect((await oa.sync())['skipped'], 'sync is off');
      expect(File('${omarchy.home}/.claude/CLAUDE.md').readAsStringSync(), contains('use pnpm'));
    },
    skip: ok ? false : 'needs sshd, python3, git and ssh-keygen',
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
