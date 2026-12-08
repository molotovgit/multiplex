import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/app_scope.dart';
import '../../app/theme.dart';
import '../../companion/companion_agent.dart';
import '../../companion/companion_scope.dart';
import '../../companion/live_sessions.dart';
import '../../data/models.dart';
import '../../sessions/session_manager.dart';
import '../common/widgets.dart';
import '../computers/computer_screen.dart';
import '../hosts/host_connector.dart';
import '../settings/settings_widgets.dart';
import 'continue_work_screen.dart';
import 'live_sessions_screen.dart';
import 'memory_history_screen.dart';
import 'root_password_dialog.dart';

/// The Omarchy companion for one computer: connects, then shows
/// [CompanionPanel]. The connection stays open, so Claude's questions keep
/// coming to the phone.
class CompanionScreen extends StatefulWidget {
  const CompanionScreen({super.key, required this.host});

  final Host host;

  static Future<void> open(BuildContext context, Host host) =>
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => CompanionScreen(host: host)));

  @override
  State<CompanionScreen> createState() => _CompanionScreenState();
}

class _CompanionScreenState extends State<CompanionScreen> {
  LiveSession? _session;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _connect());
  }

  Future<void> _connect() async {
    final session = await HostConnector.connect(context, widget.host);
    if (!mounted) return;
    if (session == null) {
      Navigator.of(context).pop();
      return;
    }
    setState(() => _session = session);
  }

  @override
  Widget build(BuildContext context) {
    final session = _session;
    final companion = CompanionScope.maybeOf(context);
    return Scaffold(
      appBar: AppBar(title: Text(widget.host.title)),
      body: session == null || companion == null
          ? const Center(child: CircularProgressIndicator())
          : CompanionPanel(
              host: widget.host,
              agent: companion.agentFor(session),
              enroll: () => companion.enroll(session),
              remove: () => companion.remove(session),
              continueWork: (agent) => ContinueWorkScreen.open(context, session, agent),
            ),
    );
  }
}

/// What the companion offers on one computer, given its [agent].
class CompanionPanel extends StatefulWidget {
  const CompanionPanel({
    super.key,
    required this.host,
    required this.agent,
    required this.enroll,
    required this.remove,
    required this.continueWork,
  });

  final Host host;
  final CompanionAgent agent;

  /// Installs or updates the agent with the current settings.
  final Future<Map<String, dynamic>> Function() enroll;
  final Future<void> Function() remove;
  final void Function(CompanionAgent agent) continueWork;

  @override
  State<CompanionPanel> createState() => _CompanionPanelState();
}

class _CompanionPanelState extends State<CompanionPanel> {
  AgentStatus? _status;
  List<AiTool>? _tools;
  TmuxState? _tmux;
  List<String> _themes = const [];
  String _theme = '';
  double? _volume;
  String? _busy;
  String? _error;
  final _prompt = TextEditingController();

  CompanionAgent get _agent => widget.agent;

  bool get _enrolled => AppScope.watch(context).companion.isMachine(widget.host.id);

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void dispose() {
    _prompt.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    final companion = CompanionScope.read(context);
    try {
      final status = await _agent.status();
      companion?.noteStatus(widget.host.id, status);
      if (mounted) setState(() => _status = status);
      await _loadTools();
      if (status.omarchy) await _loadDesktop();
    } on AgentError {
      // Not installed yet: the setup button says so.
      if (mounted) setState(() => _status = null);
    }
  }

  Future<void> _loadTools() async {
    try {
      final tools = await _agent.tools();
      final tmux = await _agent.tmux();
      if (!mounted) return;
      setState(() {
        _tools = tools;
        _tmux = tmux;
      });
    } on AgentError {
      // An older agent: no tool switches.
    }
  }

  Future<void> _loadDesktop() async {
    final themes = await _agent.desktop('themes');
    final volume = await _agent.desktop('volume');
    if (!mounted) return;
    setState(() {
      _themes = [for (final t in themes['themes'] as List? ?? const []) '$t'];
      _theme = themes['current'] as String? ?? '';
      _volume = (volume['volume'] as num?)?.toDouble();
    });
  }

  /// Runs [step] with a busy note; errors show under the header.
  Future<void> _do(String what, Future<void> Function() step, {String? done}) async {
    setState(() {
      _busy = what;
      _error = null;
    });
    try {
      await step();
      if (done != null && mounted) Toast.show(context, done);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  Future<void> _setUp() => _do('Setting up this computer…', () async {
    final result = await widget.enroll();
    if (result['ok'] == false && result['error'] != null) {
      _error = 'Set up, but the first sync failed: ${result['error']}';
    }
    await _refresh();
  }, done: 'This computer is a companion');

  Future<void> _rootPassword() async {
    final companion = CompanionScope.read(context);
    if (companion == null) return;
    final saved = companion.rootPassword(widget.host.id) != null;
    final answer = await RootPasswordDialog.ask(context, widget.host.title, canForget: saved);
    if (answer == null) return;
    companion.saveRootPassword(widget.host.id, answer.password.isEmpty ? null : answer.password);
    // The computer learns whether to send sudo prompts here.
    if (_enrolled) await _setUp();
  }

  Future<void> _desktop(String action, [String? value, String? input, String? done]) =>
      _do('Working…', () => _agent.desktop(action, value, input), done: done);

  @override
  Widget build(BuildContext context) {
    final colors = AppColorsTheme.of(context);
    final text = Theme.of(context).textTheme;
    final status = _status;
    final companion = AppScope.watch(context).companion;
    final rootSaved = companion.rootPasswords.containsKey(widget.host.id);
    return RefreshIndicator(
      onRefresh: _refresh,
      child: ContentWidth(
        child: ListView(
          padding: const EdgeInsets.only(bottom: 32),
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Row(
                children: [
                  Icon(Icons.hub_outlined, color: colors.accent),
                  const SizedBox(width: 12),
                  Expanded(child: Text(_enrolled ? 'Companion is on' : 'Not a companion yet', style: text.titleMedium)),
                  FilledButton.tonal(
                    onPressed: _busy != null ? null : _setUp,
                    child: Text(_enrolled ? 'Update' : 'Set up'),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!_enrolled)
                    const HelpText(
                      'Setting up installs a small helper (Python 3) and hooks for the AI tools there: their memory syncs '
                      'with your hub, and its questions come to this phone.',
                    ),
                  if (_busy != null) ...[const SizedBox(height: 8), BusyNote(_busy!)],
                  if (_error != null) ...[const SizedBox(height: 8), NoticeBox(tone: NoticeTone.error, text: _error!)],
                ],
              ),
            ),
            if (_enrolled && status != null) ...[
              const SectionHeader('AI memory'),
              ListTile(
                leading: const Icon(Icons.sync),
                title: Text(companion.memorySync ? status.syncLabel() : 'Sync is off'),
                subtitle: status.lastError.isNotEmpty
                    ? Text(status.lastError, style: TextStyle(color: colors.danger))
                    : null,
                trailing: TextButton(
                  onPressed: _busy != null || !companion.memorySync
                      ? null
                      : () => _do('Syncing…', () async {
                          await _agent.sync();
                          await _refresh();
                        }, done: 'Memory is in step'),
                  child: const Text('Sync now'),
                ),
              ),
              ListTile(
                leading: const Icon(Icons.play_circle_outline),
                title: const Text('Continue work'),
                subtitle: const Text('Pick up an AI session from any computer, here'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => widget.continueWork(_agent),
              ),
              ListTile(
                leading: const Icon(Icons.history),
                title: const Text('Memory history'),
                subtitle: const Text('See and restore earlier versions'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => MemoryHistoryScreen.open(context, _agent, widget.host.title),
              ),
              ListTile(
                leading: const Icon(Icons.admin_panel_settings_outlined),
                title: const Text('Root by fingerprint'),
                subtitle: Text(rootSaved ? 'On: sudo asks this phone' : 'Off: sudo asks in the terminal'),
                trailing: const Icon(Icons.chevron_right),
                onTap: _busy != null ? null : _rootPassword,
              ),
              ..._aiTools(colors),
            ],
            // A computer with the full Multiplex program has its own page for
            // the desktop (the panel there does what the section below does).
            if (widget.host.computer) ...[
              const SectionHeader('Desktop'),
              ListTile(
                leading: const Icon(Icons.desktop_windows_outlined),
                title: const Text('Desktop, files and more'),
                subtitle: const Text('The screen, panel, touchpad, sharing and what the phone lends it'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => ComputerScreen.open(context, widget.host),
              ),
            ] else if (_enrolled && (status?.omarchy ?? false))
              ..._omarchy(colors),
            if (_enrolled) ...[
              const SectionHeader('This computer'),
              ListTile(
                leading: Icon(Icons.link_off, color: colors.danger),
                title: Text('Stop being a companion', style: TextStyle(color: colors.danger)),
                subtitle: const Text('Removes the hooks; memory stays in the hub'),
                onTap: _busy != null
                    ? null
                    : () async {
                        final sure = await Confirm.ask(
                          context,
                          title: 'Stop the companion?',
                          message: 'The AI on ${widget.host.title} will no longer sync memory or ask this phone.',
                          action: 'Stop',
                        );
                        if (sure) await _do('Removing…', widget.remove);
                      },
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// The AI tools the companion looks after here, whether they start in
  /// tmux so the phone can message them, and the ones running now.
  List<Widget> _aiTools(AppColors colors) {
    final tools = [...?_tools?.where((t) => t.shown)];
    final tmux = _tmux;
    final relayed = [
      for (final t in tools)
        if (t.enabled && t.installed && t.relay) t.label,
    ];
    final names = switch (relayed.length) {
      0 => 'your AI tools',
      1 => relayed.single,
      _ => '${relayed.sublist(0, relayed.length - 1).join(', ')} and ${relayed.last}',
    };
    return [
      const SectionHeader('AI tools'),
      for (final t in tools)
        SwitchListTile(
          secondary: const Icon(Icons.smart_toy_outlined),
          title: Text(t.label),
          subtitle: Text(_toolNote(t)),
          value: t.enabled,
          onChanged: _busy != null
              ? null
              : (on) => _do('Saving…', () async {
                  final next = await _agent.setTool(t.id, on);
                  if (mounted) setState(() => _tools = next);
                }),
        ),
      if (tmux != null) ...[
        SwitchListTile(
          secondary: const Icon(Icons.terminal),
          title: const Text('Let the phone message my AIs'),
          subtitle: Text(
            'Starts $names inside tmux, so they can get messages from this phone and keep running when the '
            'window closes',
          ),
          value: tmux.on,
          onChanged: _busy != null || (tmux.missing && !tmux.on)
              ? null
              : (on) => _do('Saving…', () async {
                  final next = await _agent.setTmux(on);
                  if (mounted) setState(() => _tmux = next);
                }),
        ),
        if (tmux.missing)
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: NoticeBox(tone: NoticeTone.warning, text: 'Install tmux on this computer first'),
          ),
      ],
      ListTile(
        leading: const Icon(Icons.forum_outlined),
        title: const Text('Running AIs'),
        subtitle: const Text('Watch them work and message them'),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => LiveSessionsScreen.open(context, _agent, widget.host.title),
      ),
    ];
  }

  static String _toolNote(AiTool t) {
    if (!t.installed) return 'Not installed here';
    if (!t.enabled) return 'Off: left alone';
    final does = [if (t.memory) 'shares memory', if (t.relay) 'asks this phone', if (t.sessions) 'continues anywhere'];
    if (does.isEmpty) return 'On';
    final line = does.join(', ');
    return '${line[0].toUpperCase()}${line.substring(1)}';
  }

  List<Widget> _omarchy(AppColors colors) => [
    const SectionHeader('Omarchy'),
    Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          _Action(icon: Icons.lock_outline, label: 'Lock', onTap: () => _desktop('lock', null, null, 'Locked')),
          _Action(
            icon: Icons.content_paste_go,
            label: 'Send clipboard',
            onTap: () async {
              final clip = (await Clipboard.getData(Clipboard.kTextPlain))?.text ?? '';
              if (clip.isEmpty) {
                if (mounted) Toast.show(context, 'The phone clipboard is empty');
                return;
              }
              await _do('Sending…', () => _agent.setClipboard(clip), done: 'Sent to the computer clipboard');
            },
          ),
          _Action(
            icon: Icons.content_paste,
            label: 'Get clipboard',
            onTap: () => _do('Reading…', () async {
              final res = await _agent.desktop('clipboard-get');
              await Clipboard.setData(ClipboardData(text: res['text'] as String? ?? ''));
            }, done: 'Copied from the computer'),
          ),
          _Action(icon: Icons.skip_previous, label: 'Previous', onTap: () => _desktop('previous')),
          _Action(icon: Icons.play_arrow, label: 'Play/Pause', onTap: () => _desktop('play-pause')),
          _Action(icon: Icons.skip_next, label: 'Next', onTap: () => _desktop('next')),
        ],
      ),
    ),
    if (_volume != null)
      ListTile(
        leading: const Icon(Icons.volume_up_outlined),
        title: Slider(
          value: _volume!.clamp(0, 100),
          max: 100,
          divisions: 20,
          label: '${_volume!.round()}%',
          onChanged: (v) => setState(() => _volume = v),
          onChangeEnd: (v) => _agent.desktop('volume', '${v.round()}').ignore(),
        ),
      ),
    if (_themes.isNotEmpty)
      ListTile(
        leading: const Icon(Icons.palette_outlined),
        title: const Text('Theme'),
        subtitle: Text(_theme.isEmpty ? 'Unknown' : _theme),
        trailing: const Icon(Icons.chevron_right),
        onTap: () async {
          final pick = await showDialog<String>(
            context: context,
            builder: (context) => SimpleDialog(
              title: const Text('Omarchy theme'),
              children: [
                for (final t in _themes)
                  SimpleDialogOption(
                    onPressed: () => Navigator.pop(context, t),
                    child: Text(t, style: TextStyle(color: t == _theme ? colors.accent : null)),
                  ),
              ],
            ),
          );
          if (pick == null || pick == _theme) return;
          await _desktop('theme-set', pick, null, 'Theme changed');
          if (mounted && _error == null) setState(() => _theme = pick);
        },
      ),
    Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      child: TextField(
        controller: _prompt,
        decoration: InputDecoration(
          labelText: 'Ask the computer\'s agent',
          hintText: 'Opens a terminal there with this prompt',
          suffixIcon: IconButton(
            tooltip: 'Start',
            icon: const Icon(Icons.send),
            onPressed: () {
              final prompt = _prompt.text.trim();
              if (prompt.isEmpty) return;
              _prompt.clear();
              _desktop('agent', prompt, null, 'Started on the computer');
            },
          ),
        ),
      ),
    ),
  ];
}

class _Action extends StatelessWidget {
  const _Action({required this.icon, required this.label, required this.onTap});

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) =>
      OutlinedButton.icon(onPressed: onTap, icon: Icon(icon, size: 18), label: Text(label));
}
