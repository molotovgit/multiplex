import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/app_scope.dart';
import '../../app/theme.dart';
import '../../companion/companion_agent.dart';
import '../../companion/companion_scope.dart';
import '../../companion/live_sessions.dart';
import '../../data/models.dart';
import '../common/widgets.dart';
import '../computers/computer_screen.dart';
import '../hosts/host_connector.dart';
import '../settings/settings_widgets.dart';
import '../terminal/terminal_screen.dart';
import 'inbox_sheet.dart';

/// Whether a polling screen should ask again: it is the top screen and the
/// app is in front.
bool _onScreen(BuildContext context) {
  final app = WidgetsBinding.instance.lifecycleState;
  return context.mounted &&
      (ModalRoute.of(context)?.isCurrent ?? true) &&
      (app == null || app == AppLifecycleState.resumed);
}

/// The AI sessions running in tmux on one computer, refreshed while open.
/// Each opens [LiveSessionScreen], where it can be followed and messaged.
class LiveSessionsScreen extends StatefulWidget {
  const LiveSessionsScreen({
    super.key,
    required this.agent,
    required this.machineName,
    this.host,
    this.every = const Duration(seconds: 3),
  });

  final CompanionAgent agent;
  final String machineName;

  /// The computer, so an empty list can offer a terminal there.
  final Host? host;

  /// How often the list is asked for again.
  final Duration every;

  static Future<void> open(BuildContext context, CompanionAgent agent, String machineName, {Host? host}) => Navigator.of(context)
      .push(
        MaterialPageRoute<void>(
          builder: (_) => LiveSessionsScreen(agent: agent, machineName: machineName, host: host),
        ),
      );

  /// The running AIs of [host] when its AI is set up (connecting to it
  /// first); otherwise its page, where the AI is set up.
  static Future<void> openOn(BuildContext context, Host host) async {
    final companion = CompanionScope.read(context);
    if (companion == null || !AppScope.store(context).companion.isMachine(host.id)) {
      Toast.show(context, 'AI is not set up on ${host.title} yet.');
      await ComputerScreen.open(context, host);
      return;
    }
    final session = await HostConnector.connect(context, host);
    if (session == null || !context.mounted) return;
    await open(context, companion.agentFor(session), host.title, host: host);
  }

  @override
  State<LiveSessionsScreen> createState() => _LiveSessionsScreenState();
}

class _LiveSessionsScreenState extends State<LiveSessionsScreen> {
  List<RunningAi>? _ais;
  Map<String, String> _labels = const {};
  TmuxState? _tmux;
  String? _error;
  bool _loading = false;
  bool _turningOn = false;
  Timer? _timer;

  CompanionAgent get _agent => widget.agent;

  @override
  void initState() {
    super.initState();
    _load();
    _loadLabels();
    _timer = Timer.periodic(widget.every, (_) {
      if (_onScreen(context)) _load();
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _loadLabels() async {
    try {
      final tools = await _agent.tools();
      if (mounted) setState(() => _labels = {for (final t in tools) t.id: t.label});
    } on AgentError {
      // Ids stand in for names.
    }
  }

  Future<void> _load() async {
    if (_loading) return;
    _loading = true;
    try {
      final ais = await _agent.live();
      final tmux = ais.isEmpty && _tmux == null ? await _agent.tmux() : _tmux;
      if (mounted) {
        setState(() {
          _ais = ais;
          _tmux = tmux;
          _error = null;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      _loading = false;
    }
  }

  Future<void> _turnOn() async {
    setState(() => _turningOn = true);
    try {
      final tmux = await _agent.setTmux(true);
      if (mounted) setState(() => _tmux = tmux);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _turningOn = false);
    }
  }

  String _label(RunningAi ai) => _labels[ai.tool] ?? (ai.tool.isEmpty ? 'AI' : ai.tool);

  @override
  Widget build(BuildContext context) {
    final ais = _ais;
    return Scaffold(
      appBar: AppBar(title: const Text('Running AIs')),
      body: ais == null && _error == null
          ? const Center(child: CircularProgressIndicator())
          : RefreshIndicator(
              onRefresh: _load,
              child: ContentWidth(
                child: ListView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  padding: const EdgeInsets.only(bottom: 32),
                  children: [
                    if (_error != null)
                      Padding(
                        padding: const EdgeInsets.all(16),
                        child: NoticeBox(tone: NoticeTone.error, title: 'Could not ask the computer', text: _error!),
                      ),
                    if (ais != null && ais.isEmpty) _empty(),
                    if (ais != null && ais.isNotEmpty) ...[
                      SectionHeader('On ${widget.machineName}'),
                      for (final ai in ais)
                        _RunningTile(
                          ai: ai,
                          label: _label(ai),
                          onTap: () => Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              builder: (_) => LiveSessionScreen(agent: _agent, ai: ai, toolLabel: _label(ai)),
                            ),
                          ),
                        ),
                    ],
                  ],
                ),
              ),
            ),
    );
  }

  /// A new terminal on the computer, to install tmux or start an AI.
  Future<void> _terminal() async {
    final session = await HostConnector.connect(context, widget.host!);
    if (session != null && mounted) await TerminalScreen.openNew(context, session);
  }

  Widget _empty() {
    final tmux = _tmux;
    final terminal = widget.host == null ? null : _terminal;
    if (tmux != null && tmux.missing) {
      return EmptyState(
        icon: Icons.terminal,
        title: 'Install tmux on this computer first',
        message:
            'The phone can message an AI only when it runs inside tmux. Install it there (on Omarchy: '
            'sudo pacman -S tmux); this list updates by itself.',
        actionLabel: terminal == null ? null : 'Open a terminal',
        onAction: terminal,
      );
    }
    if (tmux != null && !tmux.on) {
      return EmptyState(
        icon: Icons.terminal,
        title: 'The phone cannot message your AIs yet',
        message:
            'Turn this on and the AI tools start inside tmux when you open them in a terminal on '
            '${widget.machineName}. They then show up here, take messages from this phone and keep running when '
            'the window closes.',
        actionLabel: _turningOn ? 'Turning on…' : 'Turn it on',
        onAction: _turningOn ? null : _turnOn,
      );
    }
    return EmptyState(
      icon: Icons.smart_toy_outlined,
      title: 'No AI is running',
      message: 'Start an AI tool in a terminal on ${widget.machineName}; it shows up here.',
      actionLabel: terminal == null ? null : 'Open a terminal',
      onAction: terminal,
    );
  }
}

class _RunningTile extends StatelessWidget {
  const _RunningTile({required this.ai, required this.label, required this.onTap});

  final RunningAi ai;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = AppColorsTheme.of(context);
    final text = Theme.of(context).textTheme;
    final reply = ai.lastReply.trim();
    return ListTile(
      leading: const Icon(Icons.smart_toy_outlined),
      title: Row(
        children: [
          Expanded(child: Text(label, overflow: TextOverflow.ellipsis)),
          const SizedBox(width: 8),
          RunningStateChip(ai.state),
        ],
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          MonoText(ai.cwd.isEmpty ? '~' : ai.cwd, maxLines: 1, style: text.bodySmall?.copyWith(color: colors.muted)),
          if (reply.isNotEmpty)
            Text(
              reply,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: text.bodyMedium?.copyWith(color: colors.muted),
            ),
        ],
      ),
      trailing: const Icon(Icons.chevron_right),
      onTap: onTap,
    );
  }
}

/// "Working", "Waiting for you" or "Asking", as a small coloured label.
class RunningStateChip extends StatelessWidget {
  const RunningStateChip(this.state, {super.key});

  final RunningState state;

  @override
  Widget build(BuildContext context) {
    final colors = AppColorsTheme.of(context);
    final (tint, icon) = switch (state) {
      RunningState.working => (colors.muted, Icons.autorenew),
      RunningState.waiting => (colors.live, Icons.chat_bubble_outline),
      RunningState.asking => (colors.accent, Icons.help_outline),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(color: tint.withValues(alpha: 0.14), borderRadius: BorderRadius.circular(999)),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: tint),
          const SizedBox(width: 4),
          Text(state.label, style: Theme.of(context).textTheme.labelMedium?.copyWith(color: tint)),
        ],
      ),
    );
  }
}

/// One running AI: its terminal (read only, refreshed while shown), its
/// last reply, and a box to message it once it waits for the user.
class LiveSessionScreen extends StatefulWidget {
  const LiveSessionScreen({
    super.key,
    required this.agent,
    required this.ai,
    required this.toolLabel,
    this.every = const Duration(milliseconds: 1500),
  });

  final CompanionAgent agent;

  /// The AI as the list last saw it.
  final RunningAi ai;
  final String toolLabel;

  /// How often the terminal is read again.
  final Duration every;

  @override
  State<LiveSessionScreen> createState() => _LiveSessionScreenState();
}

class _LiveSessionScreenState extends State<LiveSessionScreen> {
  late RunningAi _ai = widget.ai;
  String _screen = '';
  bool _ended = false;
  bool _sending = false;
  String? _error;
  Future<void>? _loading;
  Timer? _timer;
  final _box = TextEditingController();
  final _scroll = ScrollController();

  CompanionAgent get _agent => widget.agent;

  bool get _canSend => !_ended && !_sending && _ai.state == RunningState.waiting;

  @override
  void initState() {
    super.initState();
    _box.addListener(() => setState(() {}));
    _refresh();
    _timer = Timer.periodic(widget.every, (_) {
      if (_loading == null && !_ended && _onScreen(context)) _refresh();
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _box.dispose();
    _scroll.dispose();
    super.dispose();
  }

  /// Reads the AI's state and terminal; waits for a read already under way
  /// and then reads again, so what follows sees fresh state.
  Future<void> _refresh() async {
    while (_loading != null) {
      await _loading;
    }
    final load = _read();
    _loading = load;
    try {
      await load;
    } finally {
      _loading = null;
    }
  }

  Future<void> _read() async {
    try {
      final now = (await _agent.live()).where((a) => a.key == _ai.key).firstOrNull;
      if (now == null) {
        if (mounted) setState(() => _ended = true);
        return;
      }
      final screen = await _agent.screen(_ai.key);
      if (!mounted) return;
      final atBottom = !_scroll.hasClients || _scroll.position.pixels >= _scroll.position.maxScrollExtent - 24;
      setState(() {
        _ai = now;
        _screen = screen;
      });
      if (atBottom) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
        });
      }
    } on AgentError catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  Future<void> _send() async {
    final text = _box.text;
    if (text.trim().isEmpty || !_canSend) return;
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      // The turn the user saw: if the AI moved on since, the computer says so.
      final turn = await _agent.send(_ai.key, _ai.turn, text);
      if (mounted) {
        _box.clear();
        setState(() => _ai = _ai.withState(RunningState.working, turn));
      }
    } on AgentError catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _sending = false);
    }
    await _refresh();
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppColorsTheme.of(context);
    final text = Theme.of(context).textTheme;
    final reply = _ai.lastReply.trim();
    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(widget.toolLabel),
            MonoText(
              _ai.cwd.isEmpty ? '~' : _ai.cwd,
              maxLines: 1,
              style: text.bodySmall?.copyWith(color: colors.muted),
            ),
          ],
        ),
        actions: [if (!_ended) Padding(padding: const EdgeInsets.only(right: 12), child: RunningStateChip(_ai.state))],
      ),
      body: SafeArea(
        child: ContentWidth(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: Container(
                  margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                  decoration: BoxDecoration(
                    color: colors.raised,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: colors.outline),
                  ),
                  child: SingleChildScrollView(
                    controller: _scroll,
                    padding: const EdgeInsets.all(10),
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: MonoText(_screen.trimRight(), style: text.bodySmall?.copyWith(fontSize: 11, height: 1.25)),
                    ),
                  ),
                ),
              ),
              if (reply.isNotEmpty) _LastReply(reply),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_ended)
                      const NoticeBox(tone: NoticeTone.info, text: 'This AI session has ended.')
                    else if (_error != null)
                      NoticeBox(tone: NoticeTone.error, text: _error!),
                    if (!_ended && _ai.state == RunningState.asking) ...[
                      if (_error != null) const SizedBox(height: 8),
                      FilledButton.tonalIcon(
                        onPressed: () => InboxSheet.open(context),
                        icon: const Icon(Icons.mark_chat_unread_outlined),
                        label: const Text('Answer it'),
                      ),
                    ],
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _box,
                        minLines: 1,
                        maxLines: 5,
                        enabled: !_ended,
                        textCapitalization: TextCapitalization.sentences,
                        decoration: InputDecoration(
                          hintText: switch (_ai.state) {
                            _ when _ended => 'Ended',
                            RunningState.waiting => 'Message ${widget.toolLabel}',
                            RunningState.working => 'You can send when it is done',
                            RunningState.asking => 'Answer its question first',
                          },
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: _canSend && _box.text.trim().isNotEmpty ? _send : null,
                      child: Text(_sending ? 'Sending…' : 'Send'),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The AI's last answer, in a short scrollable box.
class _LastReply extends StatelessWidget {
  const _LastReply(this.reply);

  final String reply;

  @override
  Widget build(BuildContext context) {
    final colors = AppColorsTheme.of(context);
    final text = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(color: colors.surface, borderRadius: BorderRadius.circular(12)),
        constraints: const BoxConstraints(maxHeight: 132),
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Last reply',
                style: text.labelLarge?.copyWith(color: colors.muted, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 4),
              SelectableText(reply, style: text.bodyMedium),
            ],
          ),
        ),
      ),
    );
  }
}
