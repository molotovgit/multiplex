import 'dart:convert';
import 'dart:io' show gzip;

import 'package:flutter_test/flutter_test.dart';
import 'package:multiplex/companion/companion_agent.dart';
import 'package:multiplex/companion/companion_requests.dart';
import 'package:multiplex/companion/companion_service.dart';
import 'package:multiplex/companion/companion_settings.dart';
import 'package:multiplex/data/models.dart';
import 'package:multiplex/data/vault_document.dart';
import 'package:multiplex/data/vault_store.dart';
import 'package:multiplex/sessions/session_manager.dart';
import 'package:multiplex/src/rust/api/ssh_types.dart';

import 'package:multiplex/data/vault_backend.dart';

ExecOutput ok(Object json) => ExecOutput(stdout: '${jsonEncode(json)}\n', stderr: '', exitCode: 0, truncated: false);

/// Records commands and answers each from [reply].
class FakeComputer {
  FakeComputer(this.reply);

  final ExecOutput Function(String command) reply;
  final commands = <String>[];

  Future<ExecOutput> run(String command) async {
    commands.add(command);
    return reply(command);
  }
}

/// Decodes the `printf %s <base64> | base64 -d` input of a command.
String inputOf(String command) =>
    utf8.decode(base64.decode(RegExp(r'printf %s (\S+) \| base64 -d').firstMatch(command)!.group(1)!));

void main() {
  group('CompanionSettings', () {
    test('reads GitHub repositories however they are pasted', () {
      expect(CompanionSettings.repositoryFrom('https://github.com/me/claude-memory'), 'me/claude-memory');
      expect(CompanionSettings.repositoryFrom('git@github.com:me/claude-memory.git'), 'me/claude-memory');
      expect(CompanionSettings.repositoryFrom(' me/claude-memory '), 'me/claude-memory');
      expect(CompanionSettings.validRepository('me/claude-memory'), isTrue);
      expect(CompanionSettings.validRepository('me'), isFalse);
      expect(CompanionSettings.validRepository('me/x; rm -rf /'), isFalse);
    });

    test('builds the git address for each kind of hub', () {
      const github = CompanionSettings(hub: SessionsHub.github, repository: 'me/mem');
      expect(github.remoteUrl(null), 'git@github.com:me/mem.git');
      const vps = Host(id: 'v', label: 'vps', address: '95.1.2.3', port: 2222, username: 'root');
      const server = CompanionSettings(hub: SessionsHub.vps, hubHostId: 'v');
      expect(server.remoteUrl(vps), 'ssh://root@95.1.2.3:2222/~/multiplex-memory.git');
      expect(server.copyWith(hubPath: '/srv/mem.git').remoteUrl(vps), 'ssh://root@95.1.2.3:2222/srv/mem.git');
      expect(server.remoteUrl(null), isNull);
      expect(const CompanionSettings().remoteUrl(vps), isNull);
    });

    test('survives a trip through the vault and forgets deleted hosts', () async {
      final store = await VaultStore.open(MemoryBackend());
      const host = Host(id: 'h1', label: 'omarchy', address: '10.0.0.2');
      store.saveHost(host);
      store.updateCompanion(
        const CompanionSettings(
          onboarded: true,
          hub: SessionsHub.vps,
          hubHostId: 'h1',
          relay: RelayMode.locked,
          syncSessions: false,
        ).withMachine('h1').withRootPassword('h1', 'pw'),
      );
      final copy = VaultDocument.fromJson(jsonDecode(store.exportJson()) as Map<String, dynamic>).companion;
      expect(copy.onboarded, isTrue);
      expect(copy.hub, SessionsHub.vps);
      expect(copy.relay, RelayMode.locked);
      expect(copy.syncSessions, isFalse);
      expect(copy.machines, ['h1']);
      expect(copy.rootPasswords, {'h1': 'pw'});

      store.deleteHost('h1');
      expect(store.companion.machines, isEmpty);
      expect(store.companion.rootPasswords, isEmpty);
      expect(store.companion.hub, SessionsHub.none);
    });

    test('old vaults without the section start with defaults', () {
      final doc = VaultDocument.fromJson({'format': 1});
      expect(doc.companion.onboarded, isFalse);
      expect(doc.companion.syncSessions, isTrue);
      expect(doc.companion.hasHindsight, isFalse);
      expect(doc.companion.hindsightBank, 'amir');
    });
  });

  group('CompanionAgent', () {
    test('installs the script compressed and checks it runs', () async {
      final pc = FakeComputer((_) => ok({'version': '1.0.0'}));
      final version = await CompanionAgent(pc.run, script: 'print("hi")\n').install();
      expect(version, '1.0.0');
      final payload = RegExp(r'printf %s (\S+) \| base64 -d \| gzip -dc').firstMatch(pc.commands.single)!.group(1)!;
      expect(utf8.decode(gzip.decode(base64.decode(payload))), 'print("hi")\n');
      expect(pc.commands.single, contains('command -v python3'));
    });

    test('a missing Python explains itself', () async {
      final pc = FakeComputer(
        (_) =>
            const ExecOutput(stdout: '', stderr: 'Python 3 is needed on this computer', exitCode: 3, truncated: false),
      );
      expect(
        () => CompanionAgent(pc.run, script: 'x').install(),
        throwsA(isA<AgentError>().having((e) => e.message, 'message', contains('Python 3'))),
      );
    });

    test('setup passes the settings as quoted arguments', () async {
      final pc = FakeComputer((_) => ok({'ok': true}));
      await CompanionAgent(pc.run).setup(
        machine: "amir's pc",
        settings: const CompanionSettings(relay: RelayMode.locked, syncSessions: false),
        remote: 'git@github.com:me/mem.git',
        hasKey: true,
        root: true,
      );
      final c = pc.commands.single;
      expect(c, contains(r"--machine 'amir'\''s pc'"));
      expect(c, contains("--remote 'git@github.com:me/mem.git'"));
      expect(c, contains(r'--key "$HOME/.config/multiplex/hub_key"'));
      // Only sessions go through the hub now: none to carry, nothing to sync.
      expect(c, contains('--sync off'));
      expect(c, contains('--sessions off'));
      expect(c, contains('--relay locked'));
      expect(c, contains('--root on'));
    });

    test('the sudo rule gets the root password as a private file, never in a command', () async {
      final pc = FakeComputer((_) => ok({'ok': true, 'root_pam': true}));
      final files = <String, String>{};
      final agent = CompanionAgent(pc.run, writeSecret: (path, text) async => files[path] = text);
      expect(await agent.enableRootRule('hunter2'), isTrue);
      expect(files, {'.local/state/multiplex/root.in': 'hunter2'});
      expect(pc.commands.last, endsWith('root-pam enable'));
      expect(pc.commands.join('\n'), isNot(contains('hunter2')));
      // Without a way to send a private file it does nothing.
      final bare = FakeComputer((_) => ok({'ok': true, 'root_pam': true}));
      expect(await CompanionAgent(bare.run).enableRootRule('hunter2'), isFalse);
      expect(bare.commands, isEmpty);
    });

    test('sync is off without a hub', () async {
      final pc = FakeComputer((_) => ok({'ok': true}));
      await CompanionAgent(pc.run)
          .setup(machine: 'pc', settings: const CompanionSettings(), remote: null, hasKey: false, root: false);
      expect(pc.commands.single, contains('--sync off'));
      expect(pc.commands.single, contains("--key ''"));
    });

    test('answers travel base64 encoded, never as shell text', () async {
      final pc = FakeComputer((_) => ok({'ok': true}));
      await CompanionAgent(pc.run).answer('abc123def456', CompanionRequest.password(r"p'a$s `w`"));
      expect(pc.commands.single, isNot(contains('p\'a')));
      expect(jsonDecode(inputOf(pc.commands.single)), {'password': r"p'a$s `w`"});
      expect(pc.commands.single, endsWith("inbox answer 'abc123def456'"));
    });

    test('passwords are written as a private file, never on a command line', () async {
      final pc = FakeComputer((_) => ok({'ok': true}));
      final written = <String, String>{};
      final agent = CompanionAgent(pc.run, writeSecret: (path, text) async => written[path] = text);
      await agent.answer('abc123def456', CompanionRequest.password('hunter2'));
      expect(pc.commands, isEmpty);
      expect(written, {'.local/state/multiplex/inbox/abc123def456.answer': '{"password":"hunter2"}'});
      await agent.answer('abc123def456', CompanionRequest.allow());
      expect(pc.commands.single, contains('inbox answer'));
      expect(() => agent.answer('../../x', CompanionRequest.password('p')), throwsA(isA<AgentError>()));
    });

    test('the sync key and clipboard travel as private files too', () async {
      final pc = FakeComputer((_) => ok({'ok': true}));
      final written = <String, String>{};
      final agent = CompanionAgent(pc.run, writeSecret: (path, text) async => written[path] = text);
      await agent.storeKey('-----BEGIN KEY-----');
      await agent.setClipboard('token 123');
      expect(written, {
        '.config/multiplex/hub_key': '-----BEGIN KEY-----\n',
        '.local/state/multiplex/inbox/clipboard.in': 'token 123',
      });
      expect(pc.commands.join('\n'), isNot(contains('BEGIN KEY')));
      expect(pc.commands.last, endsWith("desktop 'clipboard-set' '@file'"));
    });

    test('errors from the agent become AgentError', () async {
      final pc = FakeComputer((_) => ok({'ok': false, 'error': 'push rejected'}));
      expect(() => CompanionAgent(pc.run).sync(), throwsA(isA<AgentError>()));
      final missing = FakeComputer(
        (_) => const ExecOutput(stdout: '', stderr: 'sh: multiplex-agent: not found', exitCode: 127, truncated: false),
      );
      expect(
        () => CompanionAgent(missing.run).status(),
        throwsA(isA<AgentError>().having((e) => e.message, 'message', contains('not set up'))),
      );
    });

    test('reads sessions and the status', () async {
      final pc = FakeComputer(
        (c) => c.contains('sessions list')
            ? ok({
                'sessions': [
                  {'id': 's1', 'machine': 'pc', 'cwd': '~/Work/app', 'title': 'dark mode', 'updated': 1700000000},
                ],
              })
            : ok({'ok': true, 'version': '1.0.0', 'machine': 'pc', 'hooks': true, 'last_sync': 0, 'pending': 2}),
      );
      final agent = CompanionAgent(pc.run);
      final sessions = await agent.sessions();
      expect(sessions.single.title, 'dark mode');
      expect(sessions.single.updated, isNotNull);
      final status = await agent.status();
      expect(status.hooks, isTrue);
      expect(status.lastSync, isNull);
      expect(status.pending, 2);
    });
  });

  group('CompanionRequest', () {
    test('parses questions, permissions and sudo', () {
      final batch = InboxBatch.fromJson({
        'requests': [
          {
            'id': 'q1',
            'kind': 'question',
            'machine': 'pc',
            'created': 1,
            'questions': [
              {
                'question': 'Which DB?',
                'header': 'DB',
                'multiSelect': false,
                'options': [
                  {'label': 'Postgres', 'description': 'big'},
                ],
              },
            ],
          },
          {'id': 'p1', 'kind': 'permission', 'tool': 'Bash', 'detail': 'rm -rf build'},
          {'id': 's1', 'kind': 'sudo', 'command': 'pacman -Syu'},
          {'id': 'x', 'kind': 'unknown'},
        ],
        'notices': [
          {'title': 'Claude finished', 'body': 'done', 'machine': 'pc'},
        ],
      });
      expect(batch.requests.map((r) => r.kind), [RequestKind.question, RequestKind.permission, RequestKind.sudo]);
      expect(batch.requests[0].title, 'Which DB?');
      expect(batch.requests[0].questions.single.options.single.label, 'Postgres');
      expect(batch.requests[1].title, 'Allow Bash?');
      expect(batch.requests[2].detail, 'pacman -Syu');
      expect(batch.notices.single.title, 'Claude finished');
    });

    test('a question or permission notice opens its AI, as a finished one does', () {
      CompanionNotice of(String type, [String sid = 's1']) => CompanionNotice.fromJson({'title': 't', 'body': 'b', 'type': type, 'session_id': sid});
      expect([for (final t in ['finished', 'question', 'permission', 'idle_prompt']) of(t).opensAi], [true, true, true, false]);
      expect([for (final t in ['finished', 'question', 'permission']) of(t).asks], [false, true, true]);
      // Without its session there is nothing to open.
      expect(of('question', '').opensAi, isFalse);
    });

    test('deny leaves out an empty message', () {
      expect(CompanionRequest.deny(), {'behavior': 'deny'});
      expect(CompanionRequest.deny(' no '), {'behavior': 'deny', 'message': 'no'});
    });
  });

  group('CompanionService', () {
    late VaultStore store;
    late SessionManager sessions;
    late List<String> notices;

    setUp(() async {
      store = await VaultStore.open(MemoryBackend());
      sessions = SessionManager(store);
      notices = [];
    });

    CompanionService service() => CompanionService(
      store,
      sessions,
      notify: (n) async => notices.add('${n.title}: ${plainText(n.body)}'),
      retryDelay: Duration.zero,
      pollGap: const Duration(milliseconds: 5),
    );

    final question = {
      'id': 'aaa111',
      'kind': 'question',
      'machine': 'pc',
      'created': 5,
      'questions': [
        {'question': 'Go?', 'header': 'Go', 'multiSelect': false, 'options': []},
      ],
    };

    test('shows new questions once, passes on heads-ups, and sends the answer back', () async {
      var polls = 0;
      var answered = false;
      final pc = FakeComputer((c) {
        if (c.contains('inbox answer')) answered = true;
        if (!c.contains('inbox wait')) return ok({'ok': true});
        polls++;
        return ok({
          'requests': answered ? <Object>[] : [question],
          'notices': polls == 1
              ? [
                  {'title': 'Claude finished', 'body': 'all green', 'machine': 'pc'},
                ]
              : <Object>[],
        });
      });
      final companion = service();
      addTearDown(companion.dispose);
      companion.watch('s', 'h1', CompanionAgent(pc.run));
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(companion.pending.single.hostId, 'h1');
      // The question itself gets its own notification (CompanionNotices);
      // only the computer's heads-up is posted here.
      expect(notices, ['Claude finished: all green']);

      await companion.answer(companion.pending.single, CompanionRequest.answers({'Go?': 'Yes'}));
      expect(companion.pending, isEmpty);
      final sent = pc.commands.firstWhere((c) => c.contains('inbox answer'));
      expect(jsonDecode(inputOf(sent)), {
        'answers': {'Go?': 'Yes'},
      });
      // Once answered it does not come back.
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(companion.pending, isEmpty);
    });

    test('unwatching drops that computer\'s questions', () async {
      final pc = FakeComputer(
        (c) => ok({
          'requests': [question],
          'notices': <Object>[],
        }),
      );
      final companion = service();
      addTearDown(companion.dispose);
      companion.watch('s', 'h1', CompanionAgent(pc.run));
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(companion.pending, hasLength(1));
      companion.unwatch('s');
      expect(companion.pending, isEmpty);
      expect(companion.watching, isEmpty);
    });

    test('a computer that errors is asked again later', () async {
      var calls = 0;
      final pc = FakeComputer((c) {
        calls++;
        if (calls == 1) throw Exception('channel closed');
        return ok({'requests': <Object>[], 'notices': <Object>[]});
      });
      final companion = service();
      addTearDown(companion.dispose);
      companion.watch('s', 'h1', CompanionAgent(pc.run));
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(calls, greaterThan(1));
    });

    test('root passwords are saved in the vault', () {
      final companion = service();
      addTearDown(companion.dispose);
      companion.saveRootPassword('h1', 'secret');
      expect(companion.rootPassword('h1'), 'secret');
      companion.saveRootPassword('h1', null);
      expect(companion.rootPassword('h1'), isNull);
    });
  });
}
