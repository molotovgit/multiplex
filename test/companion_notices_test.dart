import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:multiplex/companion/companion_agent.dart';
import 'package:multiplex/companion/companion_notices.dart';
import 'package:multiplex/companion/companion_requests.dart';
import 'package:multiplex/companion/companion_service.dart';
import 'package:multiplex/data/vault_backend.dart';
import 'package:multiplex/data/vault_store.dart';
import 'package:multiplex/platform/incoming_actions.dart';
import 'package:multiplex/sessions/session_manager.dart';

import 'companion_test.dart' show FakeComputer, inputOf, ok;

/// Records what would be shown on the phone.
class FakePlatform implements NoticePlatform {
  final posted = <RequestNotice>[];
  final withdrawn = <String>[];
  final notes = <String>[];
  var cleared = 0;
  var asked = 0;
  Future<void> Function(NoticeAnswer answer)? onAnswer;

  @override
  Future<void> post(RequestNotice notice) async => posted.add(notice);

  @override
  Future<void> note(String tag, String title, String body) async => notes.add('$tag: $title');

  @override
  Future<void> withdraw(String tag) async => withdrawn.add(tag);

  @override
  Future<void> clear() async => cleared++;

  @override
  Future<void> askPermission() async => asked++;

  @override
  void listen(Future<void> Function(NoticeAnswer answer) onAnswer) => this.onAnswer = onAnswer;

  @override
  void stop() => onAnswer = null;
}

CompanionRequest question({String id = 'q1', String host = 'h1', int options = 4, String text = 'Which db?'}) =>
    CompanionRequest(
      id: id,
      kind: RequestKind.question,
      machine: 'pc',
      hostId: host,
      created: DateTime(2026),
      cwd: '~/app',
      questions: [
        ClaudeQuestion(
          question: text,
          header: 'DB',
          multiSelect: false,
          options: [for (var i = 0; i < options; i++) QuestionOption('Option $i', 'about $i')],
        ),
      ],
    );

final permission = CompanionRequest(
  id: 'p1',
  kind: RequestKind.permission,
  machine: 'pc',
  hostId: 'h1',
  created: DateTime(2026),
  tool: 'Bash',
  detail: 'rm -rf build',
  description: 'Clean the build',
);

final sudo = CompanionRequest(
  id: 's1',
  kind: RequestKind.sudo,
  machine: 'pc',
  hostId: 'h1',
  created: DateTime(2026),
  detail: 'pacman -Syu',
);

List<String> keys(RequestNotice n) => [for (final a in n.actions) a.key];

void main() {
  test('a notification shows plain words, not Markdown marks', () {
    expect(
      plainText('I removed the **Flag** column from `results.dart`.\n## Next\n- see [the PR](https://x.y/1)'),
      'I removed the Flag column from results.dart.\nNext\n• see the PR',
    );
    expect(plainText('Two things:\n\n\n\n- one\n  * two\n\nDone.'), 'Two things:\n\n• one\n  • two\n\nDone.');
    expect(plainText('2 * 3 is six'), '2 * 3 is six');
  });

  TestWidgetsFlutterBinding.ensureInitialized();

  group('request to notification', () {
    test('a question: two of its choices and a Reply, every one behind the phone unlock', () {
      final n = RequestNotice.of(question(), appLock: false);
      expect(n.tag, 'h1/q1');
      expect(n.title, 'AI on pc');
      expect(n.body, contains('Which db?'));
      // Android shows three buttons at most, and Reply is one of them.
      expect(keys(n), ['choice:0', 'choice:1', 'reply']);
      expect([for (final a in n.actions) a.label], ['Option 0', 'Option 1', 'Reply']);
      expect(n.actions.every((a) => a.unlock), isTrue);
      expect(n.actions.last.reply, isTrue);
      expect(keys(RequestNotice.of(question(options: 1), appLock: false)), ['choice:0', 'reply']);
    });

    test('long choices are cut to fit their button', () {
      expect(RequestNotice.onButton('Yes'), 'Yes');
      expect(RequestNotice.onButton('x' * 40).length, RequestNotice.buttonChars);
    });

    test('several questions at once cannot be answered with one tap: only Open', () {
      final two = CompanionRequest(
        id: 'q2',
        kind: RequestKind.question,
        machine: 'pc',
        hostId: 'h1',
        created: DateTime(2026),
        questions: [...question().questions, ...question(text: 'Which port?').questions],
      );
      expect(keys(RequestNotice.of(two, appLock: false)), ['open']);
      expect(RequestNotice.answerFor(two, 'choice:0', null), isNull);
    });

    test('a permission prompt: Deny and Allow, Allow behind the phone unlock', () {
      final n = RequestNotice.of(permission, appLock: false);
      expect(n.title, 'Allow Bash?');
      expect(n.body, contains('rm -rf build'));
      expect(keys(n), ['deny', 'allow']);
      expect(n.actions.firstWhere((a) => a.key == 'allow').unlock, isTrue);
    });

    test('root requests have no answer in the notification, only Open', () {
      final n = RequestNotice.of(sudo, appLock: false);
      expect(keys(n), ['open']);
      for (final key in ['allow', 'deny', 'reply', 'choice:0', 'open']) {
        expect(RequestNotice.answerFor(sudo, key, 'hunter2'), isNull, reason: key);
      }
    });

    test('with the app lock on nothing private shows, and the only action is Open', () {
      for (final r in [question(), permission, sudo]) {
        final n = RequestNotice.of(r, appLock: true);
        expect(n.title, RequestNotice.lockedTitle);
        expect(n.body, isEmpty);
        expect(keys(n), ['open']);
        final shown = jsonEncode(n.toMap());
        for (final secret in ['Which db?', 'Option', 'rm -rf', 'pacman', 'Bash', '~/app']) {
          expect(shown, isNot(contains(secret)), reason: '${r.kind}: $secret');
        }
      }
    });

    test('each button gives the answer the inbox sheet would send', () {
      final q = question();
      expect(RequestNotice.answerFor(q, 'choice:1', null), CompanionRequest.answers({'Which db?': 'Option 1'}));
      expect(RequestNotice.answerFor(q, 'reply', ' Postgres '), CompanionRequest.answers({'Which db?': 'Postgres'}));
      expect(RequestNotice.answerFor(q, 'reply', '  '), isNull);
      // Not a button it showed.
      expect(RequestNotice.answerFor(q, 'choice:2', null), isNull);
      expect(RequestNotice.answerFor(q, 'choice:x', null), isNull);
      expect(RequestNotice.answerFor(q, 'allow', null), isNull);
      expect(RequestNotice.answerFor(permission, 'allow', null), CompanionRequest.allow());
      expect(RequestNotice.answerFor(permission, 'deny', null), CompanionRequest.deny());
      expect(RequestNotice.answerFor(permission, 'choice:0', null), isNull);
    });

    test('the version changes with what the request asks', () {
      expect(RequestNotice.versionOf(question()), RequestNotice.versionOf(question()));
      expect(RequestNotice.versionOf(question()), isNot(RequestNotice.versionOf(question(text: 'Which cache?'))));
      expect(RequestNotice.versionOf(question()), isNot(RequestNotice.versionOf(question(options: 3))));
    });

    test('a tap on the notification opens the inbox', () {
      expect(IncomingAction.parse({'type': 'inbox'}), isA<OpenInboxAction>());
    });
  });

  group('with the companion', () {
    late VaultStore store;
    late CompanionService companion;
    late FakePlatform platform;
    late CompanionNotices notices;
    late List<Map<String, Object?>> waiting;
    late FakeComputer pc;

    Map<String, Object?> asJson(CompanionRequest r) => {
      'id': r.id,
      'kind': r.kind.name,
      'machine': r.machine,
      'created': 5,
      'cwd': r.cwd,
      'tool': r.tool,
      'detail': r.detail,
      if (r.kind == RequestKind.sudo) 'command': r.detail,
      'questions': [
        for (final q in r.questions)
          {
            'question': q.question,
            'header': q.header,
            'multiSelect': q.multiSelect,
            'options': [
              for (final o in q.options) {'label': o.label, 'description': o.description},
            ],
          },
      ],
    };

    Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 60));

    List<String> answersSent() => [
      for (final c in pc.commands)
        if (c.contains('inbox answer')) inputOf(c),
    ];

    NoticeAnswer tap(RequestNotice n, String key, {String? text, String? version}) => NoticeAnswer(
      tag: n.tag,
      requestId: n.requestId,
      hostId: n.hostId,
      version: version ?? n.version,
      key: key,
      text: text,
    );

    setUp(() async {
      store = await VaultStore.open(MemoryBackend());
      waiting = [];
      pc = FakeComputer((c) {
        if (c.contains('inbox answer')) {
          final id = RegExp(r'inbox answer (\S+)').firstMatch(c)?.group(1)?.replaceAll("'", '');
          waiting.removeWhere((r) => r['id'] == id);
          return ok({'ok': true});
        }
        return ok({'requests': waiting, 'notices': <Object>[]});
      });
      companion = CompanionService(
        store,
        SessionManager(store),
        notify: (_) async {},
        retryDelay: Duration.zero,
        pollGap: const Duration(milliseconds: 5),
      );
      platform = FakePlatform();
      notices = CompanionNotices(companion, store, platform: platform);
      companion.watch('s', 'h1', CompanionAgent(pc.run));
    });

    tearDown(() {
      notices.dispose();
      companion.dispose();
    });

    test('clears leftovers from an earlier run and listens for answers', () {
      expect(platform.cleared, 1);
      expect(platform.onAnswer, isNotNull);
    });

    test('posts once per waiting request, and takes it back once answered in the app', () async {
      waiting.add(asJson(question()));
      await settle();
      expect(platform.posted.map((n) => n.tag), ['h1/q1']);
      await settle();
      expect(platform.posted, hasLength(1), reason: 'not posted again while unchanged');

      await companion.answer(companion.pending.single, CompanionRequest.answers({'Which db?': 'Option 0'}));
      expect(platform.withdrawn, ['h1/q1']);
    });

    test('taken back when the computer withdraws it (answered at the terminal)', () async {
      waiting.add(asJson(permission));
      await settle();
      expect(platform.posted.single.tag, 'h1/p1');
      waiting.clear();
      await settle();
      expect(platform.withdrawn, ['h1/p1']);
    });

    test('a button answers through the companion, as the inbox would, and the notification goes', () async {
      waiting.add(asJson(question()));
      await settle();
      await platform.onAnswer!(tap(platform.posted.single, 'choice:1'));
      expect(answersSent().map(jsonDecode), [
        {
          'answers': {'Which db?': 'Option 1'},
        },
      ]);
      expect(companion.pending, isEmpty);
      expect(platform.withdrawn, ['h1/q1']);
    });

    test('a typed reply is the answer', () async {
      waiting.add(asJson(question()));
      await settle();
      await platform.onAnswer!(tap(platform.posted.single, 'reply', text: 'SQLite, please'));
      expect(jsonDecode(answersSent().single), {
        'answers': {'Which db?': 'SQLite, please'},
      });
    });

    test('Allow on a permission prompt', () async {
      waiting.add(asJson(permission));
      await settle();
      await platform.onAnswer!(tap(platform.posted.single, 'allow'));
      expect(jsonDecode(answersSent().single), {'behavior': 'allow'});
    });

    test('stale: a button for a request that is gone answers nothing and drops the notification', () async {
      waiting.add(asJson(question()));
      await settle();
      final shown = platform.posted.single;
      waiting.clear();
      await settle();
      platform.withdrawn.clear();
      await platform.onAnswer!(tap(shown, 'choice:0'));
      expect(answersSent(), isEmpty);
      expect(platform.withdrawn, ['h1/q1']);
    });

    test('stale: a button for an older version of the request answers nothing', () async {
      waiting.add(asJson(question()));
      await settle();
      final shown = platform.posted.single;
      await platform.onAnswer!(tap(shown, 'choice:0', version: 'old'));
      expect(answersSent(), isEmpty);
      expect(companion.pending, hasLength(1));
      // Shown again as it is now.
      expect(platform.posted.last.version, shown.version);
    });

    test('stale: a button for another computer\'s request of the same id answers nothing', () async {
      waiting.add(asJson(question()));
      await settle();
      final shown = platform.posted.single;
      await platform.onAnswer!(
        NoticeAnswer(tag: 'h2/q1', requestId: 'q1', hostId: 'h2', version: shown.version, key: 'choice:0'),
      );
      expect(answersSent(), isEmpty);
      expect(platform.withdrawn, ['h2/q1']);
    });

    test('a root request is never answered from a notification', () async {
      waiting.add(asJson(sudo));
      await settle();
      final shown = platform.posted.single;
      expect(keys(shown), ['open']);
      await platform.onAnswer!(tap(shown, 'allow', text: 'hunter2'));
      expect(answersSent(), isEmpty);
      expect(companion.pending, hasLength(1));
    });

    test('turning the app lock on re-posts without content, and its buttons then answer nothing', () async {
      waiting.add(asJson(question()));
      await settle();
      final open = platform.posted.single;
      store.updateSettings(store.settings.copyWith(appLock: true));
      expect(platform.posted.last.title, RequestNotice.lockedTitle);
      expect(keys(platform.posted.last), ['open']);
      await platform.onAnswer!(tap(open, 'choice:0'));
      expect(answersSent(), isEmpty);
    });

    test('asks to post notifications when the companion is turned on, not before', () async {
      expect(platform.asked, 0);
      store.updateCompanion(store.companion.withMachine('h1'));
      expect(platform.asked, 1);
      store.updateCompanion(store.companion.withMachine('h2'));
      expect(platform.asked, 1);
    });
  });

  group('on the phone', () {
    const channel = MethodChannel('multiplex/companion-notices');
    final calls = <MethodCall>[];

    setUp(() {
      calls.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return null;
      });
    });

    tearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null),
    );

    test('a notice goes to Android with its buttons, and a pressed one comes back', () async {
      final phone = PhoneNoticePlatform();
      final n = RequestNotice.of(question(), appLock: false);
      await phone.post(n);
      expect(calls.single.method, 'post');
      final args = calls.single.arguments as Map;
      expect((args['tag'], args['requestId'], args['hostId'], args['version']), ('h1/q1', 'q1', 'h1', n.version));
      expect([for (final a in args['actions'] as List) (a as Map)['key']], ['choice:0', 'choice:1', 'reply']);

      final got = <NoticeAnswer>[];
      phone.listen((a) async => got.add(a));
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
        'multiplex/companion-notices',
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('answer', {
            'tag': 'h1/q1',
            'requestId': 'q1',
            'hostId': 'h1',
            'version': 'v',
            'key': 'reply',
            'text': 'hi',
          }),
        ),
        (_) {},
      );
      expect((got.single.key, got.single.text, got.single.version), ('reply', 'hi', 'v'));
      phone.stop();
    });

    test('anything odd from Android is not an answer', () {
      for (final odd in [null, 7, {}, {'tag': 'h1/q1'}, {'tag': '', 'requestId': 'q', 'hostId': 'h', 'version': 'v', 'key': 'k'}]) {
        expect(NoticeAnswer.parse(odd), isNull, reason: '$odd');
      }
    });
  });
}
