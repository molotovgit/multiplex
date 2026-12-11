@TestOn('linux || mac-os')
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:multiplex/companion/companion_agent.dart';
import 'package:multiplex/companion/companion_requests.dart';
import 'package:multiplex/companion/companion_settings.dart';
import 'package:multiplex/src/rust/api/ssh_types.dart';

/// The app's commands, run by a real shell against the real agent, in a
/// throwaway home folder: what happens over SSH, without the SSH.
void main() {
  final python = Process.runSync('sh', ['-c', 'command -v python3 && command -v git']).exitCode == 0;
  late Directory root;
  late String home;
  late String hub;

  Future<ExecOutput> run(String command) async {
    final r = await Process.run(
      'sh',
      ['-c', command],
      environment: {'HOME': home, 'PATH': Platform.environment['PATH']!},
    );
    return ExecOutput(stdout: r.stdout as String, stderr: r.stderr as String, exitCode: r.exitCode, truncated: false);
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('mx-e2e');
    home = '${root.path}/home';
    hub = '${root.path}/hub.git';
    await Directory('$home/.claude').create(recursive: true);
    await Process.run('git', ['init', '-q', '--bare', '-b', 'main', hub]);
  });

  tearDown(() => root.delete(recursive: true));

  test(
    'installs, syncs sessions (not memory), tells the phone of a permission and relays sudo to it',
    () async {
      final script = File('companion/agent/multiplex_agent.py').readAsStringSync();
      final agent = CompanionAgent(run, script: script);
      expect(await agent.install(), isNotEmpty);

      File('$home/.claude/CLAUDE.md').writeAsStringSync('# be brief\n');
      const sid = '5f2a9c1e-1111-2222-3333-444455556666';
      final project = Directory('$home/.claude/projects/-work-app')..createSync(recursive: true);
      File('${project.path}/$sid.jsonl').writeAsStringSync(
        '${jsonEncode({'type': 'user', 'cwd': '/work/app', 'message': {'content': 'fix the login bug'}})}\n',
      );
      final setup = await agent.setup(
        machine: 'omarchy',
        settings: const CompanionSettings(relay: RelayMode.always),
        remote: hub,
        hasKey: false,
        root: true,
      );
      expect(setup['ok'], isTrue, reason: '$setup');
      final tree = await Process.run('git', ['--git-dir', hub, 'ls-tree', '-r', '--name-only', 'memory']);
      expect(tree.stdout, contains('$sid.jsonl.parts/'));
      expect(tree.stdout, isNot(contains('CLAUDE.md')), reason: 'memory is Hindsight\'s, not the hub\'s');
      // Hindsight is not set up on this computer yet; the agent says so.
      final memory = await agent.hindsightStatus(offline: true);
      expect((memory.configured, memory.hasKey), (false, false));
      expect(memory.wired, isEmpty);
      expect(memory.tools.map((t) => t.id), containsAll(['claude', 'codex', 'opencode', 'qwen', 'cursor']));

      final settings = jsonDecode(File('$home/.claude/settings.json').readAsStringSync()) as Map;
      expect((settings['hooks'] as Map).keys, containsAll(['SessionStart', 'Stop', 'PreToolUse', 'PermissionRequest']));
      final status = await agent.status();
      expect(status.hooks, isTrue);
      expect(status.lastSync, isNotNull);

      // The phone starts watching, then Claude asks for a permission.
      await agent.waitInbox(timeout: Duration.zero);
      final hook = await Process.start(
        'sh',
        ['-c', r'"$HOME/.local/share/multiplex/multiplex-agent" hook permission'],
        environment: {'HOME': home, 'PATH': Platform.environment['PATH']!},
      );
      hook.stdin.write(
        jsonEncode({
          'tool_name': 'Bash',
          'session_id': 's1',
          'tool_input': {'command': 'make deploy'},
          'cwd': '$home/Work',
        }),
      );
      await hook.stdin.close();
      // It does not wait for the phone: the terminal asks, the phone is told.
      expect(await hook.stdout.transform(utf8.decoder).join(), isEmpty);
      expect(await hook.exitCode, 0);
      final batch = await agent.waitInbox(timeout: const Duration(seconds: 10));
      expect(batch.requests, isEmpty);
      final notice = batch.notices.single;
      expect(notice.title, 'Work · Claude needs permission');
      expect(notice.body, 'Bash: make deploy');
      expect((notice.type, notice.cwd, notice.opensAi), ('permission', '~/Work', true));

      // sudo -A asks the askpass helper, which asks the phone.
      final askpass = await Process.start(
        'sh',
        ['-c', r'"$HOME/.local/share/multiplex/askpass" "[sudo] password for amir:"'],
        environment: {'HOME': home, 'PATH': Platform.environment['PATH']!},
      );
      final sudo = (await agent.waitInbox(known: {}, timeout: const Duration(seconds: 10))).requests.single;
      expect(sudo.kind, RequestKind.sudo);
      await agent.answer(sudo.id, CompanionRequest.password(r"it's $ecret"));
      expect(await askpass.stdout.transform(utf8.decoder).join(), "it's \$ecret\n");
      expect(await askpass.exitCode, 0);

      // Turning sync off is honoured.
      final off = await agent.setup(
        machine: 'omarchy',
        settings: const CompanionSettings(syncSessions: false),
        remote: hub,
        hasKey: false,
        root: false,
      );
      expect(off['ok'], isTrue);
      expect((await agent.sync())['skipped'], 'sync is off');
      final after = jsonDecode(File('$home/.claude/settings.json').readAsStringSync()) as Map;
      expect((after['env'] as Map?)?['SUDO_ASKPASS'], isNull);
    },
    skip: python ? false : 'needs python3 and git',
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
