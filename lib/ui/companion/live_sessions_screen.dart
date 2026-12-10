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
import 'ai_terminal.dart';

/// Whether a polling screen should ask again: it is the top screen and the
/// app is in front.
bool _onScreen(BuildContext context) {
  final app = WidgetsBinding.instance.lifecycleState;
  return context.mounted &&
      (ModalRoute.of(context)?.isCurrent ?? true) &&
      (app == null || app == AppLifecycleState.resumed);
}

/// The AI sessions running in tmux on one computer, refreshed while open.
/// Tapping one shows it in a terminal on that computer, as Continue work does.
class LiveSessionsScreen extends StatefulWidget {
  const LiveSessionsScreen({
    super.key,
    required this.agent,
    required this.machineName,
    this.host,
    this.every = const Duration(seconds: 3),
    this.onOpen,
  });

  final CompanionAgent agent;
  final String machineName;

  /// The computer, so an empty list can offer a terminal there.
  final Host? host;

  /// How often the list is asked for again.
  final Duration every;

  /// For tests: what a tap on an AI does, instead of attaching a terminal.
  final Future<void> Function(RunningAi ai)? onOpen;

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

  /// Shows [ai] in a terminal on its computer, as Continue work does.
  Future<void> _open(RunningAi ai) async {
    final open = widget.onOpen;
    if (open != null) return open(ai);
    final host = widget.host;
    if (host == null) return;
    final session = await HostConnector.connect(context, host);
    if (session != null && mounted) await AiTerminal.attach(context, session, ai);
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
                          onTap: () => _open(ai),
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
      // Named after its session, as in Continue work; a new one by its tool.
      title: Text(ai.title.isEmpty ? label : ai.title, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              children: [
                if (ai.title.isNotEmpty) ...[
                  Flexible(child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: text.bodySmall?.copyWith(color: colors.accent))),
                  const SizedBox(width: 8),
                ],
                RunningStateChip(ai.state),
              ],
            ),
          ),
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
