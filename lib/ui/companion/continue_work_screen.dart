import 'package:flutter/material.dart';

import '../../app/app_scope.dart';
import '../../app/theme.dart';
import '../../companion/companion_agent.dart';
import '../../sessions/session_manager.dart';
import '../common/widgets.dart';
import '../settings/settings_widgets.dart';
import '../terminal/terminal_screen.dart';

/// Claude sessions from every computer that syncs with the hub. Picking one
/// gets it ready on this computer and continues it in a terminal here.
class ContinueWorkScreen extends StatefulWidget {
  const ContinueWorkScreen({super.key, required this.agent, required this.run, required this.here});

  final CompanionAgent agent;

  /// Runs the command that continues a session, in a terminal.
  final Future<void> Function(String command) run;

  /// This computer's name, to tell its own sessions apart.
  final String here;

  static Future<void> open(BuildContext context, LiveSession session, CompanionAgent agent) =>
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (context) => ContinueWorkScreen(
            agent: agent,
            here: session.host.title,
            run: (command) async {
              final terminal = await AppScope.sessions(context).openTerminal(session);
              terminal.type('$command\r');
              if (context.mounted) await TerminalScreen.open(context, session, terminal);
            },
          ),
        ),
      );

  @override
  State<ContinueWorkScreen> createState() => _ContinueWorkScreenState();
}

class _ContinueWorkScreenState extends State<ContinueWorkScreen> {
  late Future<List<ClaudeSession>> _sessions = widget.agent.sessions();
  String? _opening;

  Future<void> _continue(ClaudeSession session) async {
    setState(() => _opening = session.id);
    try {
      final command = await widget.agent.prepareSession(session.id);
      await widget.run(command);
    } catch (e) {
      if (mounted) Toast.show(context, 'Could not continue: $e');
    } finally {
      if (mounted) setState(() => _opening = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppColorsTheme.of(context);
    return Scaffold(
      appBar: AppBar(title: Text('Continue work on ${widget.here}')),
      body: FutureBuilder(
        future: _sessions,
        builder: (context, snap) {
          if (snap.connectionState != ConnectionState.done) return const Center(child: CircularProgressIndicator());
          if (snap.hasError) {
            return EmptyState(
              icon: Icons.cloud_off,
              title: 'Could not read sessions',
              message: '${snap.error}',
              actionLabel: 'Try again',
              onAction: () => setState(() => _sessions = widget.agent.sessions()),
            );
          }
          final sessions = snap.data!;
          if (sessions.isEmpty) {
            return const EmptyState(
              icon: Icons.history,
              title: 'No sessions yet',
              message: 'Sessions from every computer appear here once they sync.',
            );
          }
          return ContentWidth(
            child: ListView.builder(
              itemCount: sessions.length,
              itemBuilder: (context, i) {
                final s = sessions[i];
                final elsewhere = s.machine.isNotEmpty && s.machine != widget.here;
                return ListTile(
                  enabled: _opening == null,
                  leading: Icon(elsewhere ? Icons.devices_other : Icons.computer, color: colors.accent),
                  title: Text(s.title.isEmpty ? 'Untitled session' : s.title, maxLines: 2),
                  subtitle: MonoText(
                    [if (elsewhere) 'from ${s.machine}', s.cwd, if (s.branch.isNotEmpty) s.branch].join(' · '),
                    style: TextStyle(color: colors.muted, fontSize: 12),
                    maxLines: 1,
                  ),
                  trailing: _opening == s.id
                      ? const SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.play_arrow),
                  onTap: () => _continue(s),
                );
              },
            ),
          );
        },
      ),
    );
  }
}
