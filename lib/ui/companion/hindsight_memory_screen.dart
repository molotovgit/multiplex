import 'package:flutter/material.dart';

import '../../app/theme.dart';
import '../../companion/companion_agent.dart' show ago;
import '../../companion/companion_scope.dart';
import '../../companion/hindsight.dart';
import '../common/widgets.dart';
import '../settings/settings_widgets.dart';
import 'hindsight_setup_screen.dart';

/// The shared AI memory on the phone, straight from the Hindsight server:
/// search it, browse what was kept lately, add to it, and see what the
/// server is still taking in.
class HindsightMemoryScreen extends StatefulWidget {
  const HindsightMemoryScreen({super.key, this.client, this.initialTab = 0});

  /// The server; null uses the one set up in the app.
  final HindsightClient? client;
  final int initialTab;

  static Future<void> open(BuildContext context) =>
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const HindsightMemoryScreen()));

  @override
  State<HindsightMemoryScreen> createState() => _HindsightMemoryScreenState();
}

class _HindsightMemoryScreenState extends State<HindsightMemoryScreen> with SingleTickerProviderStateMixin {
  late final _tabs = TabController(length: 4, vsync: this, initialIndex: widget.initialTab);
  final _pendingKey = GlobalKey<_PendingTabState>();

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final client = widget.client ?? CompanionScope.maybeOf(context)?.hindsight;
    return Scaffold(
      appBar: AppBar(
        title: Text(client == null ? 'Memory' : 'Memory · ${client.bank}'),
        bottom: client == null
            ? null
            : TabBar(
                controller: _tabs,
                isScrollable: true,
                tabAlignment: TabAlignment.start,
                tabs: const [
                  Tab(text: 'Search'),
                  Tab(text: 'Recent'),
                  Tab(text: 'Add'),
                  Tab(text: 'Pending'),
                ],
              ),
      ),
      body: client == null
          ? ContentWidth(
              child: ListView(
                padding: const EdgeInsets.all(SettingsLayout.gutter),
                children: [
                  const HelpText('Connect your Hindsight server first, then search and add memories here.'),
                  const SizedBox(height: 12),
                  FilledButton(onPressed: () => HindsightSetupScreen.open(context), child: const Text('Set up AI memory')),
                ],
              ),
            )
          : TabBarView(
              controller: _tabs,
              children: [
                _SearchTab(client: client),
                _RecentTab(client: client),
                _AddTab(
                  client: client,
                  added: () {
                    _tabs.animateTo(3);
                    _pendingKey.currentState?.reload();
                  },
                ),
                _PendingTab(key: _pendingKey, client: client),
              ],
            ),
    );
  }
}

/// One memory: its text, then when and where it came from. Tapping shows
/// all of it.
class _MemoryTile extends StatelessWidget {
  const _MemoryTile(this.memory);

  final HindsightMemory memory;

  String get _meta => [
    if (memory.date case final d?) ago(d),
    if (memory.context.isNotEmpty) memory.context,
  ].join(' · ');

  @override
  Widget build(BuildContext context) {
    final colors = AppColorsTheme.of(context);
    return ListTile(
      title: Text(memory.text, maxLines: 4, overflow: TextOverflow.ellipsis),
      subtitle: _meta.isEmpty ? null : Text(_meta, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: colors.muted)),
      onTap: () => showModalBottomSheet<void>(
        context: context,
        showDragHandle: true,
        isScrollControlled: true,
        builder: (context) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(SettingsLayout.gutter, 0, SettingsLayout.gutter, 16),
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SelectableText(memory.text),
                  const SizedBox(height: 12),
                  if (_meta.isNotEmpty) HelpText(_meta),
                  if (memory.tags.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Wrap(spacing: 6, runSpacing: 6, children: [for (final t in memory.tags) Chip(label: Text(t))]),
                  ],
                  if (memory.documentId.isNotEmpty) ...[const SizedBox(height: 8), MonoText(memory.documentId)],
                  const SizedBox(height: 12),
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton.icon(
                      icon: const Icon(Icons.copy),
                      label: const Text('Copy'),
                      onPressed: () => Toast.copy(context, memory.text, what: 'Memory copied'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SearchTab extends StatefulWidget {
  const _SearchTab({required this.client});

  final HindsightClient client;

  @override
  State<_SearchTab> createState() => _SearchTabState();
}

class _SearchTabState extends State<_SearchTab> with AutomaticKeepAliveClientMixin {
  final _query = TextEditingController();
  List<HindsightMemory>? _results;
  bool _busy = false;
  String? _error;

  @override
  bool get wantKeepAlive => true;

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    final q = _query.text.trim();
    if (q.isEmpty) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final found = await widget.client.recall(q);
      if (mounted) setState(() => _results = found);
    } on HindsightException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final results = _results;
    return ContentWidth(
      child: ListView(
        padding: const EdgeInsets.only(bottom: 32),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(SettingsLayout.gutter, 12, SettingsLayout.gutter, 4),
            child: TextField(
              controller: _query,
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                hintText: 'What do your AIs know about…',
                prefixIcon: const Icon(Icons.search),
                suffixIcon: IconButton(icon: const Icon(Icons.arrow_forward), tooltip: 'Search', onPressed: _busy ? null : _search),
              ),
              onSubmitted: (_) => _search(),
            ),
          ),
          if (_busy) const Padding(padding: EdgeInsets.all(16), child: BusyNote('Searching…')),
          if (_error != null)
            Padding(padding: const EdgeInsets.all(16), child: NoticeBox(tone: NoticeTone.error, text: _error!)),
          if (results != null && results.isEmpty && !_busy)
            const Padding(padding: EdgeInsets.all(16), child: HelpText('Nothing in the memory matches that.')),
          if (results == null && !_busy && _error == null)
            const Padding(
              padding: EdgeInsets.all(16),
              child: HelpText('Ask in your own words: the memory answers with what fits best, from every computer.'),
            ),
          for (final m in results ?? const <HindsightMemory>[]) _MemoryTile(m),
        ],
      ),
    );
  }
}

class _RecentTab extends StatefulWidget {
  const _RecentTab({required this.client});

  final HindsightClient client;

  @override
  State<_RecentTab> createState() => _RecentTabState();
}

class _RecentTabState extends State<_RecentTab> with AutomaticKeepAliveClientMixin {
  static const _page = 50;
  final _items = <HindsightMemory>[];
  int _total = 0;
  bool _busy = false;
  String? _error;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _load(fresh: true);
  }

  Future<void> _load({bool fresh = false}) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final page = await widget.client.recent(limit: _page, offset: fresh ? 0 : _items.length);
      if (!mounted) return;
      setState(() {
        if (fresh) _items.clear();
        _items.addAll(page.items);
        _total = page.total;
      });
    } on HindsightException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return RefreshIndicator(
      onRefresh: () => _load(fresh: true),
      child: ContentWidth(
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.only(bottom: 32),
          children: [
            if (_total > 0)
              Padding(
                padding: const EdgeInsets.fromLTRB(SettingsLayout.gutter, 12, SettingsLayout.gutter, 0),
                child: HelpText('$_total memories in "${widget.client.bank}", newest first'),
              ),
            if (_error != null)
              Padding(padding: const EdgeInsets.all(16), child: NoticeBox(tone: NoticeTone.error, text: _error!)),
            if (_items.isEmpty && !_busy && _error == null)
              const Padding(padding: EdgeInsets.all(16), child: HelpText('No memories yet.')),
            for (final m in _items) _MemoryTile(m),
            if (_busy)
              const Padding(padding: EdgeInsets.all(16), child: BusyNote('Loading…'))
            else if (_items.length < _total)
              Padding(
                padding: const EdgeInsets.all(16),
                child: OutlinedButton(onPressed: _load, child: const Text('Load more')),
              ),
          ],
        ),
      ),
    );
  }
}

class _AddTab extends StatefulWidget {
  const _AddTab({required this.client, required this.added});

  final HindsightClient client;
  final VoidCallback added;

  @override
  State<_AddTab> createState() => _AddTabState();
}

class _AddTabState extends State<_AddTab> with AutomaticKeepAliveClientMixin {
  final _text = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  bool get wantKeepAlive => true;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _add() async {
    final content = _text.text.trim();
    if (content.isEmpty) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.client.retain(content);
      if (!mounted) return;
      _text.clear();
      Toast.show(context, 'Added. Hindsight is taking it in.');
      widget.added();
    } on HindsightException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return ContentWidth(
      child: ListView(
        padding: const EdgeInsets.all(SettingsLayout.gutter),
        children: [
          const HelpText(
            'Tell your AIs something to remember: a decision, a preference, how something works. Every AI tool on '
            'every computer can recall it.',
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _text,
            enabled: !_busy,
            minLines: 4,
            maxLines: 12,
            textCapitalization: TextCapitalization.sentences,
            decoration: const InputDecoration(hintText: 'For example: the staging server is staging.example.com'),
          ),
          if (_error != null) ...[const SizedBox(height: 12), NoticeBox(tone: NoticeTone.error, text: _error!)],
          const SizedBox(height: 16),
          FilledButton.icon(
            icon: const Icon(Icons.bookmark_add_outlined),
            label: const Text('Keep in memory'),
            onPressed: _busy ? null : _add,
          ),
          if (_busy) ...[const SizedBox(height: 12), const BusyNote('Adding…')],
        ],
      ),
    );
  }
}

class _PendingTab extends StatefulWidget {
  const _PendingTab({super.key, required this.client});

  final HindsightClient client;

  @override
  State<_PendingTab> createState() => _PendingTabState();
}

class _PendingTabState extends State<_PendingTab> with AutomaticKeepAliveClientMixin {
  List<HindsightOperation>? _ops;
  bool _all = false;
  bool _busy = false;
  String? _error;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    reload();
  }

  Future<void> reload() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final ops = await widget.client.operations(waitingOnly: !_all);
      if (mounted) setState(() => _ops = ops);
    } on HindsightException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  static IconData _icon(String status) => switch (status) {
    'pending' => Icons.schedule,
    'processing' => Icons.autorenew,
    'completed' => Icons.check_circle_outline,
    'failed' => Icons.error_outline,
    _ => Icons.radio_button_unchecked,
  };

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final colors = AppColorsTheme.of(context);
    final ops = _ops;
    return RefreshIndicator(
      onRefresh: reload,
      child: ContentWidth(
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.only(bottom: 32),
          children: [
            SwitchListTile(
              title: const Text('Show finished work too'),
              value: _all,
              onChanged: (on) {
                setState(() => _all = on);
                reload();
              },
            ),
            if (_error != null)
              Padding(padding: const EdgeInsets.all(16), child: NoticeBox(tone: NoticeTone.error, text: _error!)),
            if (_busy && ops == null) const Padding(padding: EdgeInsets.all(16), child: BusyNote('Loading…')),
            if (ops != null && ops.isEmpty)
              Padding(
                padding: const EdgeInsets.all(16),
                child: HelpText(_all ? 'No work yet.' : 'Nothing waiting: every memory is taken in.'),
              ),
            for (final o in ops ?? const <HindsightOperation>[])
              ListTile(
                leading: Icon(_icon(o.status), color: o.status == 'failed' ? colors.danger : null),
                title: Text([o.type.isEmpty ? 'Work' : o.type, if (o.items > 1) '${o.items} items'].join(' · ')),
                subtitle: Text(
                  [
                    o.status,
                    if (o.stage.isNotEmpty && o.waiting) o.stage,
                    if (o.created case final c?) ago(c),
                    if (o.error.isNotEmpty) o.error,
                    if (o.documentId.isNotEmpty && o.error.isEmpty) o.documentId,
                  ].join(' · '),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
        ),
      ),
    );
  }
}
