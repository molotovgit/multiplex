import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/app_scope.dart';
import '../../app/theme.dart';
import '../../companion/pairing_code.dart';
import '../../companion/pairing_flow.dart';
import '../../data/models.dart';
import '../common/widgets.dart';
import '../computers/computer_screen.dart';
import '../settings/settings_widgets.dart';

/// Pair a computer: scan the QR code that `multiplex pair` (the full
/// program) or `companion/pair.sh` shows on it, or paste its text. Nothing
/// else is typed: the code carries the addresses, the user, the computer's
/// host key and a one-time key.
///
/// Pops with the saved [Host] once paired, so the caller can go straight on
/// to the computer's page ([openThenComputer]).
class PairScreen extends StatefulWidget {
  const PairScreen({super.key, this.flow});

  /// Tests pass a stand-in.
  final PairingFlow? flow;

  /// What to run on the computer.
  static const computerCommand = 'curl -fsSL https://raw.githubusercontent.com/molotovgit/multiplex/main/companion/pair.sh | sh';

  static Future<Host?> open(BuildContext context, {PairingFlow? flow}) =>
      Navigator.of(context).push<Host>(MaterialPageRoute(builder: (_) => PairScreen(flow: flow)));

  /// Pairs, then opens the new computer's page, where its AI is set up.
  static Future<void> openThenComputer(BuildContext context) async {
    final host = await open(context);
    if (host != null && context.mounted) await ComputerScreen.open(context, host);
  }

  @override
  State<PairScreen> createState() => _PairScreenState();
}

enum _Stage { ready, confirm, pairing }

class _PairScreenState extends State<PairScreen> {
  late final PairingFlow _flow = widget.flow ?? PairingFlow(AppScope.store(context));
  final _text = TextEditingController();
  _Stage _stage = _Stage.ready;
  PairingCode? _code;
  String? _trying;
  String? _error;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _scan() async {
    setState(() => _error = null);
    String? text;
    try {
      text = await _flow.scan();
    } on PlatformException catch (e) {
      setState(() => _error = 'The scanner could not open (${e.message ?? 'it needs Google Play services'}). Paste the code instead.');
      return;
    } on MissingPluginException {
      setState(() => _error = 'Scanning is not available here. Paste the code instead.');
      return;
    }
    if (text != null && mounted) _read(text);
  }

  void _read(String text) {
    try {
      final code = _flow.read(text);
      setState(() {
        _code = code;
        _stage = _Stage.confirm;
        _error = null;
      });
    } on PairingCodeError catch (e) {
      setState(() => _error = e.message);
    }
  }

  Future<void> _pair() async {
    final code = _code!;
    setState(() {
      _stage = _Stage.pairing;
      _trying = code.addresses.first;
    });
    try {
      final host = await _flow.pair(code, onTrying: (address) {
        if (mounted) setState(() => _trying = address);
      });
      if (!mounted) return;
      HapticFeedback.mediumImpact();
      Navigator.of(context).pop(host);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _stage = _Stage.ready;
        _code = null;
        _error = e is PairingFailure ? e.message : (e is PairingCodeError ? e.message : 'Pairing failed: $e');
      });
    }
  }

  void _cancel() => setState(() {
        _stage = _Stage.ready;
        _code = null;
      });

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Pair a computer')),
      body: ContentWidth(
        child: switch (_stage) {
          _Stage.ready => _Ready(text: _text, error: _error, onScan: _scan, onPaste: () => _read(_text.text)),
          _Stage.confirm => _Confirm(code: _code!, onPair: _pair, onCancel: _cancel),
          _Stage.pairing => _Working(name: _code!.name, address: _trying ?? ''),
        },
      ),
    );
  }
}

class _Ready extends StatelessWidget {
  const _Ready({required this.text, required this.error, required this.onScan, required this.onPaste});

  final TextEditingController text;
  final String? error;
  final VoidCallback onScan;
  final VoidCallback onPaste;

  @override
  Widget build(BuildContext context) {
    final colors = AppColorsTheme.of(context);
    final theme = Theme.of(context).textTheme;
    return ListView(
      padding: const EdgeInsets.all(SettingsLayout.gutter),
      children: [
        const SizedBox(height: 16),
        Icon(Icons.qr_code_scanner, size: 56, color: colors.accent),
        const SizedBox(height: 16),
        Text('Scan the code on your computer', style: theme.titleLarge, textAlign: TextAlign.center),
        const SizedBox(height: 8),
        Text('On the computer, open a terminal and run', style: theme.bodyMedium?.copyWith(color: colors.muted), textAlign: TextAlign.center),
        const SizedBox(height: 6),
        const Center(child: MonoText(PairScreen.computerCommand, selectable: true)),
        const SizedBox(height: 6),
        Text(
          'With the Multiplex package installed there, "multiplex pair" does the same and also brings the remote desktop, files and the rest.',
          style: theme.bodySmall?.copyWith(color: colors.muted),
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 6),
        Text(
          'It shows a QR code that works once, for five minutes. No address, password or key to type.',
          style: theme.bodyMedium?.copyWith(color: colors.muted),
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 24),
        FilledButton.icon(onPressed: onScan, icon: const Icon(Icons.qr_code_scanner), label: const Text('Scan the code')),
        if (error != null) ...[const SizedBox(height: 16), NoticeBox(tone: NoticeTone.error, text: error!)],
        const SizedBox(height: 28),
        const SectionHeader('No camera?'),
        TextField(
          controller: text,
          autocorrect: false,
          enableSuggestions: false,
          maxLines: 3,
          minLines: 1,
          decoration: const InputDecoration(labelText: 'Pairing code', hintText: 'MPX1.…', helperText: 'The line of text shown under the QR code'),
        ),
        const SizedBox(height: 12),
        Align(
          alignment: Alignment.centerRight,
          child: ListenableBuilder(
            listenable: text,
            builder: (context, _) => FilledButton.tonal(onPressed: text.text.trim().isEmpty ? null : onPaste, child: const Text('Use this code')),
          ),
        ),
        const SizedBox(height: 16),
        const HelpText(
          'The phone has to reach the computer while pairing: be on the same Wi-Fi, or on the same Tailscale network.',
        ),
      ],
    );
  }
}

class _Confirm extends StatelessWidget {
  const _Confirm({required this.code, required this.onPair, required this.onCancel});

  final PairingCode code;
  final VoidCallback onPair;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final colors = AppColorsTheme.of(context);
    final theme = Theme.of(context).textTheme;
    return ListView(
      padding: const EdgeInsets.all(SettingsLayout.gutter),
      children: [
        const SizedBox(height: 16),
        Icon(Icons.computer, size: 56, color: colors.accent),
        const SizedBox(height: 16),
        Text('Pair with ${code.name} (${code.user}@${code.addresses.first})?', style: theme.titleLarge, textAlign: TextAlign.center),
        const SizedBox(height: 12),
        Text(
          'This phone gets its own key on ${code.name}, so it can log in as ${code.user} from now on.',
          style: theme.bodyMedium?.copyWith(color: colors.muted),
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 16),
        Center(child: MonoText(code.hostKeyFingerprint, style: theme.bodySmall?.copyWith(color: colors.muted))),
        if (code.addresses.length > 1) ...[
          const SizedBox(height: 6),
          Text('Also tries ${code.addresses.skip(1).join(', ')}', style: theme.bodySmall?.copyWith(color: colors.muted), textAlign: TextAlign.center),
        ],
        const SizedBox(height: 28),
        FilledButton(onPressed: onPair, child: const Text('Pair')),
        const SizedBox(height: 8),
        TextButton(onPressed: onCancel, child: const Text('Cancel')),
      ],
    );
  }
}

class _Working extends StatelessWidget {
  const _Working({required this.name, required this.address});

  final String name;
  final String address;

  @override
  Widget build(BuildContext context) {
    final colors = AppColorsTheme.of(context);
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox.square(dimension: 32, child: CircularProgressIndicator(strokeWidth: 3, color: colors.accent)),
          const SizedBox(height: 20),
          Semantics(liveRegion: true, child: Text('Pairing with $name…', style: Theme.of(context).textTheme.titleMedium)),
          const SizedBox(height: 6),
          Text(address, style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.muted)),
        ],
      ),
    );
  }
}
