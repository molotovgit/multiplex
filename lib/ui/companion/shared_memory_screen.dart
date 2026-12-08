import 'package:flutter/material.dart';

import '../../app/app_scope.dart';
import '../../app/terminal_fonts.dart';
import '../../companion/companion_agent.dart';
import '../../companion/companion_scope.dart';
import '../../data/models.dart';
import '../common/widgets.dart';
import '../hosts/host_connector.dart';
import '../settings/settings_widgets.dart';

/// The shared memory: notes every AI tool reads on every computer. Read and
/// saved through the first connected companion computer, which syncs it to
/// the others.
class SharedMemoryScreen extends StatefulWidget {
  const SharedMemoryScreen({super.key});

  static Future<void> open(BuildContext context) =>
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const SharedMemoryScreen()));

  @override
  State<SharedMemoryScreen> createState() => _SharedMemoryScreenState();
}

class _SharedMemoryScreenState extends State<SharedMemoryScreen> {
  CompanionAgent? _agent;

  /// The computer it is read and saved through.
  String _through = '';
  String _saved = '';
  bool _loading = true;
  bool _saving = false;
  String? _error;
  final _box = TextEditingController();

  bool get _changed => _box.text != _saved;

  @override
  void initState() {
    super.initState();
    _box.addListener(() => setState(() {}));
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  @override
  void dispose() {
    _box.dispose();
    super.dispose();
  }

  /// Connects to [host], then reads the shared memory through it.
  Future<void> _connect(Host host) async {
    final session = await HostConnector.connect(context, host);
    if (session == null || !mounted) return;
    setState(() => _loading = true);
    await _load();
  }

  Future<void> _load() async {
    final first = CompanionScope.read(context)?.connectedAgents.entries.firstOrNull;
    if (first == null) {
      setState(() => _loading = false);
      return;
    }
    _agent = first.value;
    _through = AppScope.store(context).host(first.key)?.title ?? first.key;
    try {
      final text = await first.value.sharedGet();
      if (!mounted) return;
      _saved = text;
      _box.text = text;
    } catch (e) {
      if (mounted) _error = '$e';
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _save() async {
    final agent = _agent;
    if (agent == null) return;
    final text = _box.text;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await agent.sharedSet(text);
      _saved = text;
      if (mounted) Toast.show(context, text.trim().isEmpty ? 'Shared memory ended' : 'Saved and synced');
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = AppScope.watch(context).settings;
    final mono = TerminalFonts.byId(settings, settings.terminalFontId).family;
    final agent = _agent;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Shared memory'),
        actions: [
          TextButton(
            onPressed: agent != null && !_loading && !_saving && _changed ? _save : null,
            child: Text(_saving ? 'Saving…' : 'Save'),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : SafeArea(
              child: ContentWidth(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const HelpText(
                        'Notes every AI tool reads. They are put into each AI tool\'s instruction file on every '
                        'computer with AI when it syncs. Leave it empty to stop sharing.',
                      ),
                      if (agent == null) ...[
                        const SizedBox(height: 12),
                        const NoticeBox(
                          tone: NoticeTone.info,
                          title: 'Connect to a computer',
                          text: 'Shared memory is read and saved through one of your computers with AI.',
                        ),
                        const SizedBox(height: 12),
                        for (final host in [
                          for (final h in AppScope.watch(context).hosts)
                            if (AppScope.watch(context).companion.isMachine(h.id)) h,
                        ])
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: FilledButton.tonalIcon(
                              onPressed: () => _connect(host),
                              icon: const Icon(Icons.computer_outlined),
                              label: Text('Connect to ${host.title}'),
                            ),
                          ),
                      ] else ...[
                        if (_saving) ...[const SizedBox(height: 12), BusyNote('Saving and syncing through $_through…')],
                        if (_error != null) ...[
                          const SizedBox(height: 12),
                          NoticeBox(tone: NoticeTone.error, text: _error!),
                        ],
                        const SizedBox(height: 12),
                        Expanded(
                          child: TextField(
                            controller: _box,
                            expands: true,
                            maxLines: null,
                            minLines: null,
                            enabled: !_saving,
                            textAlignVertical: TextAlignVertical.top,
                            style: TextStyle(fontFamily: mono, fontSize: 13, height: 1.35),
                            decoration: InputDecoration(
                              hintText: '- Prefer small, focused changes.\n- Explain before deleting files.',
                              helperText: 'Through $_through',
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
    );
  }
}
