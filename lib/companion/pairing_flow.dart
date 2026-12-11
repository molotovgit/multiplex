import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart' show AnyhowException;

import '../data/models.dart';
import '../data/vault_store.dart';
import '../sessions/computer_pairing.dart';
import '../sessions/connect_flow.dart';
import '../src/rust/api/keys.dart' show KeyKind;
import '../src/rust/api/ssh.dart';
import '../src/rust/api/pairing.dart';
import '../src/rust/api/ssh_types.dart';
import '../ui/keys/key_tools.dart';
import 'pairing_code.dart';

/// Pairing went wrong; [message] is a sentence for the user.
class PairingFailure implements Exception {
  const PairingFailure(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Pairs this phone with a computer from the code `companion/pair.sh` shows:
/// logs in with the code's one-time key, trusting only the host key in the
/// code (so no "trust this server?" question, and nobody can sit in
/// between), hands over this phone's own public key, and saves the computer.
///
/// A code from `multiplex pair` (the full program, which pair.sh hands over
/// to where it is installed) goes to [ComputerPairing] instead, and the
/// computer is saved with its remote features.
class PairingFlow {
  PairingFlow(
    this._store, {
    SshConnector? connector,
    KeyTools keys = const NativeKeyTools(),
    MethodChannel channel = const MethodChannel('multiplex/pair'),
    DateTime Function()? clock,
    ComputerPairing? computer,
  })  : _connector = connector ?? ((options) => SshSession.connect(options: options)),
        _computer = computer ?? ComputerPairing(_store, channel: channel),
        // ignore: prefer_initializing_formals
        _keys = keys,
        // ignore: prefer_initializing_formals
        _channel = channel,
        _clock = clock ?? DateTime.now;

  final VaultStore _store;
  final SshConnector _connector;
  final KeyTools _keys;
  final MethodChannel _channel;
  final DateTime Function() _clock;
  final ComputerPairing _computer;

  /// The key that is this phone's identity on paired computers. Its own
  /// key, never shared (the sessions sync key is copied to every computer,
  /// so it must not log in anywhere).
  static const phoneKeyName = ComputerPairing.phoneKeyName;

  /// Opens Google's code scanner (no camera permission needed). Null when
  /// the user closed it. Throws [PlatformException] or
  /// [MissingPluginException] where there is no scanner.
  Future<String?> scan() => _channel.invokeMethod<String>('scan');

  /// Reads a code without pairing yet. Throws [PairingCodeError].
  PairingCode read(String text) {
    if (!PairingCode.isProgramCode(text)) return PairingCode.decode(text, now: _clock());
    final PairingInfo info;
    try {
      info = _computer.read(text);
    } catch (e) {
      throw PairingCodeError(PairingCodeProblem.invalid, _sentence(e));
    }
    return PairingCode.program(
      text: text.trim(),
      name: info.name,
      user: info.user,
      // Never empty: a code without a home-network address has a Tailscale name.
      addresses: [...info.addresses, ?info.tailscale],
      port: info.port,
      hostKey: info.hostKey,
      expires: _clock().add(Duration(seconds: info.secondsLeft)),
      tailscale: info.tailscale,
    );
  }

  /// The core's own words, without the exception's wrapping.
  static String _sentence(Object error) {
    final text = error is AnyhowException ? error.message : '$error';
    final sentence = text.split('\n').first.trim();
    return sentence.isEmpty ? 'Pairing failed.' : '${sentence[0].toUpperCase()}${sentence.substring(1)}${sentence.endsWith('.') ? '' : '.'}';
  }

  StoredKey? get _phoneKey => _store.keys.where((k) => k.name == phoneKeyName && !k.encrypted).firstOrNull;

  Future<StoredKey> _ensurePhoneKey() async {
    final existing = _phoneKey;
    if (existing != null) return existing;
    final made = await _keys.generate(KeyKind.ed25519, comment: 'multiplex-phone');
    final key = StoredKey(
      id: VaultStore.newId(),
      name: phoneKeyName,
      privatePem: made.privatePem,
      publicOpenssh: made.publicOpenssh,
      fingerprint: made.fingerprint,
      algorithm: made.algorithm,
      encrypted: false,
      createdAt: DateTime.now(),
    );
    _store.saveKey(key);
    return key;
  }

  /// Pairs and saves. Returns the saved computer. [onTrying] is told each
  /// address as it is tried. Throws [PairingFailure] or [PairingCodeError].
  Future<Host> pair(PairingCode code, {void Function(String address)? onTrying}) async {
    if (code.fromProgram) {
      onTrying?.call(code.addresses.first);
      try {
        return await _computer.pair(code.text!);
      } catch (e) {
        throw PairingFailure(_sentence(e));
      }
    }
    if (_clock().isAfter(code.expires)) throw const PairingFailure('The pairing code has expired. Run pair.sh again on the computer.');
    final key = await _ensurePhoneKey();
    final parts = key.publicOpenssh.trim().split(RegExp(r'\s+'));
    final publicLine = '${parts[0]} ${parts[1]}';

    SshSession? session;
    String? reached;
    PairingFailure? problem;
    for (final address in code.addresses) {
      onTrying?.call(address);
      try {
        session = await _connector(ConnectOptions(
          host: address,
          port: code.port,
          username: code.user,
          credentials: Credentials(privateKey: code.privateKey),
          // Pinned: only the computer whose key is in the code.
          trustedHostKeys: [code.hostKey],
          keepaliveSecs: 0,
          connectTimeoutSecs: 8,
          forwardAgent: false,
          viaTailscale: false,
        ));
        reached = address;
        break;
      } on ConnectError catch (error) {
        switch (error) {
          case ConnectError_HostKeyUnknown() || ConnectError_HostKeyChanged():
            // Someone else answered at this address. Never log in there.
            problem = PairingFailure(
              'The computer at $address is not the one that showed the code (its key does not match). '
              'Nothing was sent to it.',
            );
          case ConnectError_AuthFailed():
            throw const PairingFailure(
              'The computer no longer accepts this code: it was used, or it expired. Run pair.sh again for a new one.',
            );
          case ConnectError_Network() || ConnectError_Timeout():
            continue; // Not reachable this way: try the next address.
          default:
            problem ??= PairingFailure('Could not log in to $address: $error');
        }
      } catch (error) {
        problem ??= PairingFailure('Could not log in to $address: $error');
      }
    }
    if (session == null || reached == null) {
      throw problem ??
          PairingFailure(
            'Could not reach ${code.name} at ${code.addresses.join(', ')}. Be on the same network as the computer, '
            'or signed in to the same Tailscale.',
          );
    }

    final ExecOutput out;
    try {
      // The one-time key can only run the finisher, which reads this line.
      out = await session.exec(command: publicLine, maxBytes: 4096);
    } finally {
      try {
        await session.disconnect();
      } catch (_) {
        // Already closed by the computer: the finisher ends the session.
      }
    }
    if (out.stdout.trim() != 'paired') {
      final why = out.stderr.trim().replaceFirst(RegExp(r'^pair-finish:\s*'), '');
      throw PairingFailure(why.isEmpty ? '${code.name} did not accept this phone.' : '${code.name} refused: $why');
    }

    // The host key from the code is trusted for every address the computer
    // answers to, so connecting later never asks about it either.
    final hostKey = HostKeyInfo(algorithm: 'ssh-ed25519', fingerprint: code.hostKeyFingerprint, publicKey: code.hostKey);
    for (final address in code.addresses) {
      _store.trustHostKey(address, code.port, hostKey);
    }

    final known = _store.hosts
        .where((h) => h.username == code.user && h.port == code.port && (code.addresses.contains(h.address) || h.label == code.name))
        .firstOrNull;
    final host = (known ?? Host(id: VaultStore.newId(), label: code.name, address: reached)).copyWith(
      label: known == null || known.label.isEmpty ? code.name : known.label,
      address: reached,
      port: code.port,
      username: code.user,
      authMode: AuthMode.key,
      keyId: () => key.id,
      password: () => null,
      jumpHostId: () => null,
    );
    _store.saveHost(host);
    return host;
  }
}
