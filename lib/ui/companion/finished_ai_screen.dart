import 'package:flutter/material.dart';

import '../../app/app_scope.dart';
import '../../app/theme.dart';
import '../../companion/companion_agent.dart';
import '../../companion/companion_scope.dart';
import '../../data/models.dart';
import '../../platform/incoming_actions.dart';
import '../../sessions/session_manager.dart';
import '../common/widgets.dart';
import '../hosts/host_connector.dart';
import '../settings/settings_widgets.dart';
import '../terminal/terminal_screen.dart';
import 'live_sessions_screen.dart';

/// Where a tap on an AI's "finished" notification lands. While it looks
/// for that AI on its computer it shows the reply. An AI still running in
/// tmux then opens on its own screen, with its live view and message box.
/// Otherwise the reply stays, with a button that continues the session in
/// a terminal.
class FinishedAiScreen extends StatefulWidget {
  const FinishedAiScreen({super.key, required this.host, required this.action, this.connect, this.agentFor});

  final Host host;
  final OpenAiAction action;

  /// For tests: the computer's agent, instead of connecting to it.
  final Future<LiveSession?> Function(BuildContext context, Host host)? connect;
  final CompanionAgent Function(LiveSession session)? agentFor;

  static Future<void> open(BuildContext context, Host host, OpenAiAction action) => Navigator.of(context).push(
    MaterialPageRoute<void>(builder: (_) => FinishedAiScreen(host: host, action: action)),
  );

  static String labelOf(String tool) => switch (tool) {
    'claude' => 'Claude Code',
    'codex' => 'Codex',
    '' => 'AI',
    _ => tool,
  };

  @override
  State<FinishedAiScreen> createState() => _FinishedAiScreenState();
}

class _FinishedAiScreenState extends State<FinishedAiScreen> {
  bool _looking = true;
  bool _continuing = false;
  String? _problem;
  LiveSession? _session;
  CompanionAgent? _agent;

  OpenAiAction get _action => widget.action;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _find());
  }

  Future<void> _find() async {
    final companion = CompanionScope.read(context);
    final agentFor = widget.agentFor ?? companion?.agentFor;
    if (agentFor == null || (widget.agentFor == null && !AppScope.store(context).companion.isMachine(widget.host.id))) {
      setState(() {
        _looking = false;
        _problem = 'AI is not set up on ${widget.host.title} any more.';
      });
      return;
    }
    final session = await (widget.connect ?? HostConnector.connect)(context, widget.host);
    if (!mounted) return;
    if (session == null) {
      setState(() {
        _looking = false;
        _problem = 'Could not reach ${widget.host.title}.';
      });
      return;
    }
    final agent = agentFor(session);
    try {
      final running = (await agent.live()).where((a) => a.sessionId == _action.sessionId).firstOrNull;
      if (running != null && mounted) {
        var label = FinishedAiScreen.labelOf(running.tool);
        try {
          label = (await agent.tools()).where((t) => t.id == running.tool).firstOrNull?.label ?? label;
        } on AgentError {
          // The plain name will do.
        }
        if (!mounted) return;
        await Navigator.of(context).pushReplacement(
          MaterialPageRoute<void>(builder: (_) => LiveSessionScreen(agent: agent, ai: running, toolLabel: label)),
        );
        return;
      }
    } on AgentError {
      // Messages from the phone are off there: the session can still be continued.
    }
    if (mounted) {
      setState(() {
        _looking = false;
        _session = session;
        _agent = agent;
      });
    }
  }

  Future<void> _continue() async {
    final (session, agent) = (_session, _agent);
    if (session == null || agent == null) return;
    setState(() => _continuing = true);
    try {
      final command = await agent.prepareSession(_action.sessionId);
      if (!mounted) return;
      final terminal = await AppScope.sessions(context).openTerminal(session);
      terminal.type('$command\r');
      if (mounted) await TerminalScreen.open(context, session, terminal);
    } catch (e) {
      if (mounted) Toast.show(context, 'Could not continue: $e');
    } finally {
      if (mounted) setState(() => _continuing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppColorsTheme.of(context);
    final text = Theme.of(context).textTheme;
    final where = _action.cwd.isEmpty ? widget.host.title : '${widget.host.title} · ${_action.cwd}';
    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(_action.title.isEmpty ? '${FinishedAiScreen.labelOf(_action.agent)} finished' : _action.title),
            MonoText(where, maxLines: 1, style: text.bodySmall?.copyWith(color: colors.muted)),
          ],
        ),
      ),
      body: SafeArea(
        child: ContentWidth(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                  child: Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: colors.raised,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: colors.outline),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Last reply', style: text.labelLarge?.copyWith(color: colors.muted, fontWeight: FontWeight.w600)),
                        const SizedBox(height: 6),
                        SelectableText(_action.reply.isEmpty ? 'It finished without a reply.' : _action.reply, style: text.bodyMedium),
                      ],
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                child: _looking
                    ? Row(
                        children: [
                          const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                          const SizedBox(width: 12),
                          Expanded(child: Text('Looking for it on ${widget.host.title}…', style: text.bodyMedium)),
                        ],
                      )
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (_problem != null)
                            NoticeBox(tone: NoticeTone.error, text: _problem!)
                          else ...[
                            Text(
                              'It is not running where the phone can write to it, so it continues in a terminal.',
                              style: text.bodySmall?.copyWith(color: colors.muted),
                            ),
                            const SizedBox(height: 8),
                            FilledButton.icon(
                              onPressed: _continuing ? null : _continue,
                              icon: const Icon(Icons.play_arrow),
                              label: Text(_continuing ? 'Opening…' : 'Continue this session'),
                            ),
                          ],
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
