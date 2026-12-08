import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// Why a scanned or pasted pairing code cannot be used.
enum PairingCodeProblem { notACode, damaged, tooNew, expired, invalid }

class PairingCodeError implements Exception {
  const PairingCodeError(this.problem, this.message);

  final PairingCodeProblem problem;

  /// A sentence for the user.
  final String message;

  @override
  String toString() => message;
}

/// What the QR code from `companion/pair.sh` carries:
///
///     MPX1.<base64url of JSON, no padding>
///     {"v":1,"id":"<32 hex>","name":"<hostname>","user":"<login>",
///      "addresses":["192.168.1.5","100.101.102.103"],"port":22,
///      "hostKey":"ssh-ed25519 AAAA…","key":"<one-time private key, OpenSSH>",
///      "exp":<unix seconds>}
///
/// The phone logs in with [privateKey] (which may only run the pairing
/// finisher, for five minutes), trusting nothing but [hostKey], and sends
/// its own public key.
///
/// `multiplex pair` (the full Multiplex program) shows a code with the same
/// prefix and shorter field names ([isProgramCode]); the Rust core reads and
/// pairs those, and [PairingCode.program] holds what it read, with the code
/// itself in [text].
class PairingCode {
  const PairingCode({
    required this.id,
    required this.name,
    required this.user,
    required this.addresses,
    required this.port,
    required this.hostKey,
    required this.privateKey,
    required this.expires,
  }) : text = null,
       tailscale = null;

  /// A code from `multiplex pair`, as the Rust core read it.
  const PairingCode.program({
    required String this.text,
    required this.name,
    required this.user,
    required this.addresses,
    required this.port,
    required this.hostKey,
    required this.expires,
    this.tailscale,
  }) : id = '',
       privateKey = '';

  /// The code as scanned, for a code from `multiplex pair`; null for one
  /// from pair.sh.
  final String? text;

  /// The computer's name on the tailnet (codes from `multiplex pair`).
  final String? tailscale;

  /// Whether this code is from `multiplex pair`, which pairs the computer
  /// with its remote desktop and the rest.
  bool get fromProgram => text != null;

  /// Whether [text] is a code from `multiplex pair` rather than pair.sh:
  /// both start with [prefix]; the program's fields are one letter long.
  static bool isProgramCode(String text) {
    final trimmed = text.trim();
    if (!trimmed.startsWith(prefix)) return false;
    try {
      final json = jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(trimmed.substring(prefix.length)))));
      return json is Map && json.containsKey('n') && json.containsKey('k') && !json.containsKey('name');
    } on FormatException {
      return false;
    }
  }

  static const prefix = 'MPX1.';
  static const version = 1;

  final String id;

  /// The computer's name, shown in the app and used as the host's label.
  final String name;
  final String user;

  /// Where to reach the computer, best first (home network, then Tailscale).
  final List<String> addresses;
  final int port;

  /// The computer's SSH host key, `ssh-ed25519 <base64>`.
  final String hostKey;

  /// The one-time key, OpenSSH private key text.
  final String privateKey;
  final DateTime expires;

  Duration timeLeft(DateTime now) => expires.difference(now);

  /// `SHA256:…`, as OpenSSH shows it.
  String get hostKeyFingerprint => fingerprintOf(hostKey);

  static String fingerprintOf(String publicKeyLine) {
    final blob = base64.decode(publicKeyLine.trim().split(RegExp(r'\s+'))[1]);
    return 'SHA256:${base64.encode(sha256.convert(blob).bytes).replaceAll('=', '')}';
  }

  /// Reads a scanned or pasted code and checks every field. Throws
  /// [PairingCodeError].
  static PairingCode decode(String text, {DateTime? now}) {
    final trimmed = text.trim();
    if (!trimmed.startsWith(prefix)) {
      if (trimmed.startsWith('MPX')) throw _tooNew;
      throw const PairingCodeError(PairingCodeProblem.notACode, 'This is not a Multiplex pairing code.');
    }
    final body = trimmed.substring(prefix.length);
    if (body.isEmpty || body.length > 4096 || !RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(body)) throw _damaged;
    final Object? json;
    try {
      json = jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(body))));
    } on FormatException {
      throw _damaged;
    }
    if (json is! Map<String, Object?>) throw _damaged;
    final v = json['v'];
    if (v is! int) throw _damaged;
    if (v != version) throw _tooNew;

    final id = json['id'], name = json['name'], user = json['user'], addresses = json['addresses'];
    final port = json['port'], hostKey = json['hostKey'], key = json['key'], exp = json['exp'];
    if (id is! String || name is! String || user is! String || addresses is! List || port is! int) throw _damaged;
    if (hostKey is! String || key is! String || exp is! int) throw _damaged;
    if (addresses.any((a) => a is! String)) throw _damaged;

    if (!_validId(id)) throw _invalid('The pairing code has a bad id.');
    if (!_validHostName(name) || !_validUser(user) || port < 1 || port > 65535) {
      throw _invalid('The pairing code names the computer badly.');
    }
    final list = addresses.cast<String>();
    if (list.isEmpty) throw _invalid('The pairing code has no address.');
    if (list.length > 8 || list.any((a) => !_validHostName(a))) throw _invalid('The pairing code has a bad address.');
    if (ed25519KeyBytes(hostKey) == null) throw _invalid('The pairing code has a bad host key.');
    if (!_validPrivateKey(key)) throw _invalid('The pairing code has a bad key.');

    final expires = DateTime.fromMillisecondsSinceEpoch(exp * 1000, isUtc: true);
    if ((now ?? DateTime.now()).isAfter(expires)) {
      throw const PairingCodeError(PairingCodeProblem.expired, 'The pairing code has expired. Run pair.sh again on the computer for a new one.');
    }
    final parts = hostKey.trim().split(RegExp(r'\s+'));
    return PairingCode(
      id: id,
      name: name,
      user: user,
      addresses: List.unmodifiable(list),
      port: port,
      hostKey: '${parts[0]} ${parts[1]}',
      privateKey: key.endsWith('\n') ? key : '$key\n',
      expires: expires,
    );
  }

  /// The 32 key bytes of an `ssh-ed25519 <base64> [comment]` line, when it
  /// is exactly that.
  static Uint8List? ed25519KeyBytes(String line) {
    if (line.contains('\n') || line.contains('\r')) return null;
    final parts = line.trim().split(RegExp(r'\s+'));
    if (parts.length < 2 || parts.length > 3 || parts[0] != 'ssh-ed25519') return null;
    final Uint8List blob;
    try {
      blob = base64.decode(parts[1]);
    } on FormatException {
      return null;
    }
    const header = [0, 0, 0, 11, 115, 115, 104, 45, 101, 100, 50, 53, 53, 49, 57, 0, 0, 0, 32];
    if (blob.length != 51) return null;
    for (var i = 0; i < header.length; i++) {
      if (blob[i] != header[i]) return null;
    }
    return blob.sublist(19);
  }

  static const _damaged = PairingCodeError(PairingCodeProblem.damaged, 'The pairing code is damaged. Scan it again, or copy all of it.');
  static const _tooNew = PairingCodeError(PairingCodeProblem.tooNew, 'The pairing code is from a newer Multiplex. Update the app.');
  static PairingCodeError _invalid(String message) => PairingCodeError(PairingCodeProblem.invalid, message);

  static bool _validId(String id) => RegExp(r'^[0-9a-f]{8,64}$').hasMatch(id);

  static bool _validUser(String user) => RegExp(r'^[A-Za-z0-9._-]{1,32}$').hasMatch(user);

  /// A host name or address: nothing a shell or a URL would trip on.
  static bool _validHostName(String host) => RegExp(r'^[A-Za-z0-9._:-]{1,253}$').hasMatch(host);

  static bool _validPrivateKey(String key) {
    if (key.length > 4096) return false;
    final lines = key.trim().split('\n');
    if (lines.length < 3) return false;
    if (lines.first != '-----BEGIN OPENSSH PRIVATE KEY-----' || lines.last != '-----END OPENSSH PRIVATE KEY-----') return false;
    return lines.sublist(1, lines.length - 1).every((l) => RegExp(r'^[A-Za-z0-9+/=]+$').hasMatch(l));
  }
}
