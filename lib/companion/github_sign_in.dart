import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// A reply from GitHub: the HTTP status and the body, parsed as JSON.
typedef GitHubReply = ({int status, Map<String, dynamic> json});

/// Sends one request to GitHub. [form] goes as a form, [json] as JSON.
typedef GitHubSend = Future<GitHubReply> Function(
  String method,
  Uri uri, {
  String? token,
  Map<String, String>? form,
  Map<String, dynamic>? json,
});

/// Something the user can act on: shown as it is.
class GitHubSignInException implements Exception {
  const GitHubSignInException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// The code the user types on github.com/login/device.
class DeviceCode {
  const DeviceCode({
    required this.userCode,
    required this.verificationUri,
    required this.deviceCode,
    required this.interval,
    required this.expiresAt,
  });

  final String userCode;
  final Uri verificationUri;
  final String deviceCode;
  final Duration interval;
  final DateTime expiresAt;
}

/// Signs in to GitHub once, with GitHub's device flow, to make the private
/// sessions repository and give it the sync key. The sign-in is used for
/// those two steps only and never stored: afterwards computers sync with the
/// deploy key, which reaches that one repository and nothing else.
class GitHubSignIn {
  GitHubSignIn({String? clientId, GitHubSend? send, Future<void> Function(Duration)? wait})
    : clientId = clientId ?? configuredClientId,
      _send = send ?? _https,
      _wait = wait ?? Future<void>.delayed;

  /// The OAuth app's client ID (public; there is no secret in the app).
  /// Multiplex's own app, or another with --dart-define=GITHUB_CLIENT_ID=...
  static const configuredClientId = String.fromEnvironment('GITHUB_CLIENT_ID', defaultValue: 'Ov23liEKTHZ9MKKmR5Qb');

  /// Whether this build can sign in to GitHub.
  static bool get available => configuredClientId.isNotEmpty;

  /// Making a private repository needs the "repo" scope.
  static const scope = 'repo';

  final String clientId;
  final GitHubSend _send;
  final Future<void> Function(Duration) _wait;

  /// Asks GitHub for a code to show the user.
  Future<DeviceCode> start() async {
    final reply = await _send(
      'POST',
      Uri.https('github.com', '/login/device/code'),
      form: {'client_id': clientId, 'scope': scope},
    );
    final j = reply.json;
    if (reply.status != 200 || j['device_code'] is! String) {
      throw GitHubSignInException('GitHub did not start the sign-in: ${_why(j)}');
    }
    return DeviceCode(
      userCode: j['user_code'] as String,
      verificationUri: Uri.parse(j['verification_uri'] as String? ?? 'https://github.com/login/device'),
      deviceCode: j['device_code'] as String,
      interval: Duration(seconds: (j['interval'] as num?)?.toInt() ?? 5),
      expiresAt: DateTime.now().add(Duration(seconds: (j['expires_in'] as num?)?.toInt() ?? 900)),
    );
  }

  /// Waits until the user approves on GitHub; returns the one-time token.
  /// Stops when [cancelled] says so (returns null).
  Future<String?> approved(DeviceCode code, {bool Function()? cancelled}) async {
    var interval = code.interval;
    while (DateTime.now().isBefore(code.expiresAt)) {
      await _wait(interval);
      if (cancelled?.call() ?? false) return null;
      final j = (await _send(
        'POST',
        Uri.https('github.com', '/login/oauth/access_token'),
        form: {
          'client_id': clientId,
          'device_code': code.deviceCode,
          'grant_type': 'urn:ietf:params:oauth:grant-type:device_code',
        },
      )).json;
      final token = j['access_token'];
      if (token is String && token.isNotEmpty) return token;
      switch (j['error']) {
        case 'authorization_pending':
          continue;
        case 'slow_down':
          interval = Duration(seconds: (j['interval'] as num?)?.toInt() ?? interval.inSeconds + 5);
        case 'access_denied':
          throw const GitHubSignInException('The sign-in was declined on GitHub.');
        case 'expired_token':
          throw const GitHubSignInException('The code expired. Start again.');
        default:
          throw GitHubSignInException('GitHub refused the sign-in: ${_why(j)}');
      }
    }
    throw const GitHubSignInException('The code expired. Start again.');
  }

  /// Makes (or reuses) the private repository [name] in the signed-in
  /// account and adds [publicKey] as its deploy key with write access.
  /// Returns the repository as owner/name.
  Future<String> prepareRepository(String token, {required String publicKey, String name = 'claude-memory'}) async {
    final user = await _send('GET', Uri.https('api.github.com', '/user'), token: token);
    final login = user.json['login'];
    if (user.status != 200 || login is! String) {
      throw GitHubSignInException('Could not read the account: ${_why(user.json)}');
    }
    final repo = '$login/$name';

    final made = await _send(
      'POST',
      Uri.https('api.github.com', '/user/repos'),
      token: token,
      json: {'name': name, 'private': true, 'description': 'AI sessions, kept in step by Multiplex'},
    );
    if (made.status == 422) {
      // Already there (set up before, from another phone): only a private one will do.
      final existing = await _send('GET', Uri.https('api.github.com', '/repos/$repo'), token: token);
      if (existing.status != 200) throw GitHubSignInException('Could not use $repo: ${_why(existing.json)}');
      if (existing.json['private'] != true) {
        throw GitHubSignInException(
          '$repo exists and is public. Make it private on GitHub, or delete it, then try again.',
        );
      }
    } else if (made.status != 201) {
      throw GitHubSignInException('Could not make $repo: ${_why(made.json)}');
    }

    final key = await _send(
      'POST',
      Uri.https('api.github.com', '/repos/$repo/keys'),
      token: token,
      json: {'title': 'Multiplex sessions sync', 'key': publicKey.trim(), 'read_only': false},
    );
    if (key.status != 201) throw GitHubSignInException('Could not add the sync key to $repo: ${_why(key.json)}');
    return repo;
  }

  static String _why(Map<String, dynamic> j) =>
      (j['error_description'] ?? j['message'] ?? j['error'] ?? 'no reason given').toString();

  static Future<GitHubReply> _https(
    String method,
    Uri uri, {
    String? token,
    Map<String, String>? form,
    Map<String, dynamic>? json,
  }) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20)
      ..userAgent = 'Multiplex';
    try {
      final request = await client.openUrl(method, uri);
      request.headers
        ..set(HttpHeaders.acceptHeader, 'application/json')
        ..set('X-GitHub-Api-Version', '2022-11-28');
      if (token != null) request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      if (form != null) {
        request.headers.contentType = ContentType('application', 'x-www-form-urlencoded', charset: 'utf-8');
        request.write(Uri(queryParameters: form).query);
      } else if (json != null) {
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode(json));
      }
      final response = await request.close().timeout(const Duration(seconds: 20));
      final body = await response.transform(utf8.decoder).join().timeout(const Duration(seconds: 20));
      final decoded = body.isEmpty ? null : jsonDecode(body);
      return (status: response.statusCode, json: decoded is Map<String, dynamic> ? decoded : <String, dynamic>{});
    } on SocketException {
      throw const GitHubSignInException('Could not reach GitHub. Check the internet connection.');
    } on TimeoutException {
      throw const GitHubSignInException('GitHub did not answer in time. Try again.');
    } on HandshakeException {
      throw const GitHubSignInException('The secure connection to GitHub failed. Try another network.');
    } finally {
      client.close(force: true);
    }
  }
}
