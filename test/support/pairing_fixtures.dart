import 'dart:convert';

/// An ed25519 host key line made of 32 bytes of 7.
final String testHostKey = () {
  final blob = [0, 0, 0, 11, ...utf8.encode('ssh-ed25519'), 0, 0, 0, 32, ...List.filled(32, 7)];
  return 'ssh-ed25519 ${base64.encode(blob)}';
}();

const testOneTimeKey = '-----BEGIN OPENSSH PRIVATE KEY-----\n'
    'b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW\n'
    'QyNTUxOQAAACA=\n'
    '-----END OPENSSH PRIVATE KEY-----\n';

/// The fields of a pairing code, as pair.sh writes them.
Map<String, Object?> pairingFields({int v = 1, String name = 'desk', int exp = 1200}) => {
      'v': v,
      'id': '0123456789abcdef0123456789abcdef',
      'name': name,
      'user': 'me',
      'addresses': ['192.168.0.10', '100.64.0.7'],
      'port': 2222,
      'hostKey': testHostKey,
      'key': testOneTimeKey,
      'exp': exp,
    };

String encodePairing(Map<String, Object?> fields) => 'MPX1.${base64Url.encode(utf8.encode(jsonEncode(fields))).replaceAll('=', '')}';
