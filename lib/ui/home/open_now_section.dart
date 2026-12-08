import 'package:flutter/material.dart';

import '../../app/app_scope.dart';
import '../../app/screen_privacy.dart';
import '../../sessions/session_manager.dart';
import '../common/widgets.dart';
import '../computers/computer_screen.dart';
import '../hosts/host_connector.dart';
import '../sessions/sessions_screen.dart';
import '../terminal/terminal_screen.dart';

/// What is open right now, at the top of Home: one row per connection,
/// back to where the work is. "All" opens the full list (terminals,
/// tunnels, broadcast, recordings). Nothing shows while nothing is open.
class OpenNowSection extends StatelessWidget {
  const OpenNowSection({super.key});

  /// The full list of open connections, kept out of screenshots like the
  /// terminals it previews.
  static Future<void> openAll(BuildContext context) => Navigator.of(
    context,
  ).push(MaterialPageRoute<void>(builder: (_) => const PrivateScreen(active: true, child: SessionsScreen())));

  @override
  Widget build(BuildContext context) {
    final sessions = AppScope.sessions(context);
    return ListenableBuilder(
      listenable: sessions,
      builder: (context, _) {
        final open = sessions.sessions;
        if (open.isEmpty) return const SizedBox.shrink();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SectionHeader(
              'Open now',
              trailing: TextButton(onPressed: () => openAll(context), child: const Text('All')),
            ),
            for (final session in open) _OpenRow(session: session),
          ],
        );
      },
    );
  }
}

class _OpenRow extends StatelessWidget {
  const _OpenRow({required this.session});

  final LiveSession session;

  /// Back to the work: a computer's page, or a server's latest terminal
  /// (a new one when none is open). A dropped connection reconnects.
  Future<void> _resume(BuildContext context) async {
    if (!session.connected) {
      await HostConnector.reconnect(context, session);
      return;
    }
    if (session.host.computer) {
      await ComputerScreen.open(context, session.host);
      return;
    }
    final live = session.terminals.where((t) => !t.ended).toList();
    if (live.isEmpty) {
      await TerminalScreen.openNew(context, session);
    } else {
      await TerminalScreen.open(context, session, live.last);
    }
  }

  @override
  Widget build(BuildContext context) {
    final terminals = session.terminals.where((t) => !t.ended).length;
    final what = session.host.computer ? 'Computer' : 'Server';
    final subtitle = !session.connected
        ? 'Disconnected · tap to reconnect'
        : terminals == 0
        ? '$what · connected'
        : '$what · $terminals ${terminals == 1 ? 'terminal' : 'terminals'}';
    return ListTile(
      leading: StatusDot(live: session.connected, size: 10),
      title: Text(session.host.title),
      subtitle: Text(subtitle),
      trailing: const Icon(Icons.chevron_right),
      onTap: () => _resume(context),
    );
  }
}
