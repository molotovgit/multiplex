import 'package:flutter/material.dart';

import '../../app/app_scope.dart';
import '../../companion/companion_settings.dart';
import '../../companion/hindsight.dart';
import '../../data/vault_store.dart';
import '../common/widgets.dart';
import '../settings/settings_widgets.dart';

/// The AI memory every computer shares: a self-hosted Hindsight server.
/// Asks for its address, API key and bank, and tests them. The first step
/// of setting up AI: shown on first start, and from the AI tab.
class HindsightSetupScreen extends StatefulWidget {
  const HindsightSetupScreen({super.key, this.firstRun = false, this.send});

  /// Shown on first start: "Not now" is offered and leads into the app.
  final bool firstRun;

  /// Talks to the server; null uses the network.
  final HindsightSend? send;

  static Future<void> open(BuildContext context, {bool firstRun = false}) => Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => HindsightSetupScreen(firstRun: firstRun),
      fullscreenDialog: firstRun,
    ),
  );

  @override
  State<HindsightSetupScreen> createState() => _HindsightSetupScreenState();
}

class _HindsightSetupScreenState extends State<HindsightSetupScreen> {
  late final VaultStore _store = AppScope.store(context);
  late final CompanionSettings _saved = _store.companion;
  late final _url = TextEditingController(text: _saved.hindsightUrl);
  late final _key = TextEditingController(text: _saved.hindsightKey);
  late final _bank = TextEditingController(text: _saved.hindsightBank);
  bool _showKey = false;
  bool _busy = false;
  String? _error;

  /// What the last test found, for the values it was run with.
  String? _tested;
  String? _testNote;

  @override
  void dispose() {
    _url.dispose();
    _key.dispose();
    _bank.dispose();
    super.dispose();
  }

  String? get _cleanUrl => CompanionSettings.hindsightUrlFrom(_url.text);
  String get _cleanBank => _bank.text.trim();
  String get _cleanKey => _key.text.trim();

  /// Why the form cannot be saved yet, or null.
  String? get _problem {
    if (_cleanUrl == null) return 'Enter the server, for example http://100.64.0.1:8888';
    if (_cleanKey.isEmpty) return 'Enter the API key';
    if (!CompanionSettings.validBank(_cleanBank)) return 'A bank name is letters, digits and - _ . :';
    return null;
  }

  String get _fingerprint => '$_cleanUrl|$_cleanKey|$_cleanBank';

  void _edited(String _) => setState(() {
    _error = null;
    if (_tested != _fingerprint) _testNote = null;
  });

  Future<void> _test() async {
    final problem = _problem;
    if (problem != null) {
      setState(() => _error = problem);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _testNote = null;
    });
    try {
      final check = await HindsightClient(url: _cleanUrl!, apiKey: _cleanKey, bank: _cleanBank, send: widget.send).test();
      if (!mounted) return;
      setState(() {
        _tested = _fingerprint;
        _testNote = check.bankExists
            ? 'Connected. The bank "$_cleanBank" is there.'
            : 'Connected. The bank "$_cleanBank" is new: the first memory kept makes it.';
      });
    } on HindsightException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _save() {
    final problem = _problem;
    if (problem != null) {
      setState(() => _error = problem);
      return;
    }
    final changed = _cleanUrl != _saved.hindsightUrl || _cleanKey != _saved.hindsightKey || _cleanBank != _saved.hindsightBank;
    _store.updateCompanion(
      _store.companion.copyWith(
        onboarded: true,
        hindsightUrl: _cleanUrl,
        hindsightKey: _cleanKey,
        hindsightBank: _cleanBank,
      ),
    );
    Navigator.of(context).pop();
    final computers = _store.companion.machines.isNotEmpty;
    Toast.show(
      context,
      !changed
          ? 'AI memory is set'
          : computers
          ? 'AI memory is set. Use it on each computer from its page.'
          : 'AI memory is set. Now add a computer on the AI tab.',
    );
  }

  void _notNow() {
    _store.updateCompanion(_store.companion.copyWith(onboarded: true));
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('AI memory'),
        actions: [if (widget.firstRun) TextButton(onPressed: _notNow, child: const Text('Not now'))],
      ),
      body: ContentWidth(
        child: ListView(
          padding: const EdgeInsets.all(SettingsLayout.gutter),
          children: [
            Text('One memory for all your AIs', style: text.headlineSmall),
            const SizedBox(height: 8),
            const HelpText(
              'Your Hindsight server remembers for every AI tool (Claude Code, Codex, opencode, Qwen, Cursor) on '
              'every computer. Enter it once here; each computer is then connected from its page, and you can '
              'search and add memories from this phone.',
            ),
            const SizedBox(height: 20),
            TextField(
              key: const ValueKey('hindsight-url'),
              controller: _url,
              enabled: !_busy,
              autocorrect: false,
              keyboardType: TextInputType.url,
              decoration: const InputDecoration(labelText: 'Server', hintText: 'http://100.64.0.1:8888'),
              onChanged: _edited,
            ),
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey('hindsight-key'),
              controller: _key,
              enabled: !_busy,
              autocorrect: false,
              enableSuggestions: false,
              obscureText: !_showKey,
              decoration: InputDecoration(
                labelText: 'API key',
                helperText: 'Kept encrypted on this phone; computers get it as a private file',
                helperMaxLines: 2,
                suffixIcon: IconButton(
                  tooltip: _showKey ? 'Hide' : 'Show',
                  icon: Icon(_showKey ? Icons.visibility_off_outlined : Icons.visibility_outlined),
                  onPressed: () => setState(() => _showKey = !_showKey),
                ),
              ),
              onChanged: _edited,
            ),
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey('hindsight-bank'),
              controller: _bank,
              enabled: !_busy,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: 'Bank',
                helperText: 'One bank for every computer, so they all share the memory',
                helperMaxLines: 2,
              ),
              onChanged: _edited,
            ),
            const SizedBox(height: 16),
            OutlinedButton.icon(
              icon: const Icon(Icons.network_check),
              label: const Text('Test connection'),
              onPressed: _busy ? null : _test,
            ),
            if (_testNote != null) ...[const SizedBox(height: 12), NoticeBox(tone: NoticeTone.success, text: _testNote!)],
            if (_error != null) ...[const SizedBox(height: 12), NoticeBox(tone: NoticeTone.error, text: _error!)],
            if (_busy) ...[const SizedBox(height: 12), const BusyNote('Testing…')],
            const SizedBox(height: 24),
            FilledButton(onPressed: _busy ? null : _save, child: const Text('Save')),
          ],
        ),
      ),
    );
  }
}
