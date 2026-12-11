@TestOn('linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:multiplex/companion/companion_settings.dart';
import 'package:multiplex/data/models.dart';

import 'support/machine.dart';

void main() {
  final ok = canRunMachines();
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
      var settings = const CompanionSettings(hub: SessionsHub.vps, hubHostId: 'vps');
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

      // Laptop: Claude has memory (Hindsight's, never the hub's) and a session there.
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
      final hubTree = await vps.run('git --git-dir "\$HOME/multiplex-memory.git" ls-tree -r --name-only memory');
      expect(hubTree.stdout, contains('$sid.jsonl.parts/'));
      expect(hubTree.stdout, isNot(contains('CLAUDE.md')));
      expect(hubTree.stdout, isNot(contains('MEMORY.md')));
      // The key is private on the computer.
      expect((await laptop.run(r'stat -c %a "$HOME/.config/multiplex/hub_key"')).stdout.trim(), '600');

      // Omarchy joins: it gets the sessions, under its own home folder, and
      // none of the laptop's memory files.
      final second = await enroll(omarchy);
      expect(second['ok'], isTrue, reason: '$second');
      expect(File('${omarchy.projectDir('Work/app')}/$sid.jsonl').existsSync(), isTrue);
      expect(File('${omarchy.home}/.claude/CLAUDE.md').existsSync(), isFalse);
      expect(File('${omarchy.projectDir('Work/app')}/memory/MEMORY.md').existsSync(), isFalse);

      // Work continues on Omarchy: the laptop's session is offered and prepared.
      final oa = omarchy.agent(script);
      final sessions = await oa.sessions();
      expect(sessions.map((s) => s.id), contains(sid));
      expect(sessions.firstWhere((s) => s.id == sid).machine, 'laptop');
      final command = await oa.prepareSession(sid);
      expect(command, endsWith('claude --resume $sid'));
      expect(command, contains('${omarchy.home}/Work/app'));
      expect(File('${omarchy.projectDir('Work/app')}/$sid.jsonl').existsSync(), isTrue);

      // A session started on Omarchy reaches the laptop.
      const sid2 = '6a3b0d2f-1111-2222-3333-444455556666';
      File('${omarchy.projectDir('Work/app')}/$sid2.jsonl').writeAsStringSync(
        '${jsonEncode({'type': 'user', 'cwd': '${omarchy.home}/Work/app', 'sessionId': sid2, 'message': {'role': 'user', 'content': 'add dark mode'}})}\n',
      );
      expect((await oa.sync())['ok'], isTrue);
      final la = laptop.agent(script);
      expect((await la.sync())['ok'], isTrue);
      expect(File('${laptop.projectDir('Work/app')}/$sid2.jsonl').existsSync(), isTrue);

      // Sync turned off on Omarchy: it stops following.
      settings = settings.copyWith(syncSessions: false);
      await oa.setup(machine: 'omarchy', settings: settings, remote: remote, hasKey: true, root: false);
      expect((await oa.sync())['skipped'], 'sync is off');
    },
    skip: ok ? false : 'needs sshd, python3, git and ssh-keygen',
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
