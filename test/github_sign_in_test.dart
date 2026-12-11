import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:multiplex/companion/github_sign_in.dart';
import 'package:multiplex/ui/companion/github_sign_in_dialog.dart';

/// GitHub as the sign-in sees it: answers by method and path, and records
/// every request.
class FakeGitHub {
  FakeGitHub(this.replies);

  /// 'POST /login/oauth/access_token' → replies given in turn (the last repeats).
  final Map<String, List<GitHubReply>> replies;
  final requests =
      <({String method, String path, String? token, Map<String, String>? form, Map<String, dynamic>? json})>[];

  Future<GitHubReply> send(
    String method,
    Uri uri, {
    String? token,
    Map<String, String>? form,
    Map<String, dynamic>? json,
  }) async {
    requests.add((method: method, path: uri.path, token: token, form: form, json: json));
    final list = replies['$method ${uri.path}'];
    if (list == null) return (status: 404, json: <String, dynamic>{'message': 'Not Found'});
    return list.length > 1 ? list.removeAt(0) : list.first;
  }

  GitHubSignIn signIn() => GitHubSignIn(clientId: 'Ov23test', send: send, wait: (_) async {});
}

GitHubReply ok(Map<String, dynamic> json, [int status = 200]) => (status: status, json: json);

const _deviceCode = {
  'device_code': 'dev-123',
  'user_code': 'WDJB-MJHT',
  'verification_uri': 'https://github.com/login/device',
  'interval': 5,
  'expires_in': 900,
};

FakeGitHub happyGitHub() => FakeGitHub({
  'POST /login/device/code': [ok(_deviceCode)],
  'POST /login/oauth/access_token': [
    ok({'error': 'authorization_pending'}),
    ok({'error': 'slow_down', 'interval': 10}),
    ok({'access_token': 'gho_once', 'token_type': 'bearer'}),
  ],
  'GET /user': [
    ok({'login': 'molotovgit'}),
  ],
  'POST /user/repos': [
    ok({'full_name': 'molotovgit/claude-memory', 'private': true}, 201),
  ],
  'POST /repos/molotovgit/claude-memory/keys': [
    ok({'id': 1}, 201),
  ],
});

void main() {
  group('GitHubSignIn', () {
    test('device sign-in, then a private repository with the sync key', () async {
      final github = happyGitHub();
      final signIn = github.signIn();
      final code = await signIn.start();
      expect(code.userCode, 'WDJB-MJHT');
      expect(github.requests.first.form, {'client_id': 'Ov23test', 'scope': 'repo'});

      final token = await signIn.approved(code);
      expect(token, 'gho_once');

      final repo = await signIn.prepareRepository(token!, publicKey: 'ssh-ed25519 AAAA sync\n');
      expect(repo, 'molotovgit/claude-memory');
      final made = github.requests.firstWhere((r) => r.path == '/user/repos');
      expect(made.json, containsPair('private', true));
      final key = github.requests.firstWhere((r) => r.path.endsWith('/keys'));
      expect(key.json, {'title': 'Multiplex sessions sync', 'key': 'ssh-ed25519 AAAA sync', 'read_only': false});
      expect(key.token, 'gho_once');
    });

    test('a private repository from an earlier setup is reused', () async {
      final github = happyGitHub()
        ..replies['POST /user/repos'] = [
          ok({'message': 'name already exists on this account'}, 422),
        ]
        ..replies['GET /repos/molotovgit/claude-memory'] = [
          ok({'private': true}),
        ];
      expect(await github.signIn().prepareRepository('t', publicKey: 'k'), 'molotovgit/claude-memory');
    });

    test('an existing public repository is refused, before any key is added', () async {
      final github = happyGitHub()
        ..replies['POST /user/repos'] = [
          ok({'message': 'exists'}, 422),
        ]
        ..replies['GET /repos/molotovgit/claude-memory'] = [
          ok({'private': false}),
        ];
      await expectLater(
        github.signIn().prepareRepository('t', publicKey: 'k'),
        throwsA(isA<GitHubSignInException>().having((e) => e.message, 'message', contains('is public'))),
      );
      expect(github.requests.where((r) => r.path.endsWith('/keys')), isEmpty);
    });

    test('a declined sign-in says so', () async {
      final github = happyGitHub()
        ..replies['POST /login/oauth/access_token'] = [
          ok({'error': 'access_denied'}),
        ];
      final signIn = github.signIn();
      await expectLater(
        signIn.approved(await signIn.start()),
        throwsA(isA<GitHubSignInException>().having((e) => e.message, 'message', contains('declined'))),
      );
    });

    test('cancelling stops waiting', () async {
      final github = happyGitHub()
        ..replies['POST /login/oauth/access_token'] = [
          ok({'error': 'authorization_pending'}),
        ];
      final signIn = github.signIn();
      expect(await signIn.approved(await signIn.start(), cancelled: () => true), isNull);
    });
  });

  testWidgets('the dialog shows the code, opens GitHub and returns the repository', (tester) async {
    final github = happyGitHub();
    final opened = <Uri>[];
    String? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async => result = await showDialog<String>(
                context: context,
                builder: (_) => GitHubSignInDialog(
                  publicKey: 'ssh-ed25519 AAAA sync',
                  signIn: github.signIn(),
                  open: (uri) async => opened.add(uri),
                ),
              ),
              child: const Text('go'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    expect(result, 'molotovgit/claude-memory');
    expect(github.requests.map((r) => r.path), contains('/repos/molotovgit/claude-memory/keys'));
    expect(opened, isEmpty);
  });
}
