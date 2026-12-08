import 'package:flutter/material.dart';

import '../../app/app_scope.dart';
import '../../app/screen_privacy.dart';
import '../../sessions/session_manager.dart';
import '../common/widgets.dart';
import '../hosts/host_connector.dart';
import '../sessions/sessions_screen.dart';
import '../terminal/terminal_screen.dart';

/// Servers open right now, at the top of Home: one row each, back to the
/// terminal. Computers are left out: their own card on Home already shows
/// them connected, with a button for each thing they do. "All" opens the
/// full list (terminals, tunnels, broadcast). Nothing shows while no
/// server is open.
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
        final open = sessions.sessions.where((s) => !s.host.computer).toList();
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

  /// Back to the work: the latest terminal, or a new one when none is
  /// open. A dropped connection reconnects.
  Future<void> _resume(BuildContext context) async {
    if (!session.connected) {
      await HostConnector.reconnect(context, session);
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
    final subtitle = !session.connected
        ? 'Disconnected · tap to reconnect'
        : terminals == 0
        ? 'Connected · tap for a terminal'
        : '$terminals ${terminals == 1 ? 'terminal' : 'terminals'} open';
    return ListTile(
      leading: StatusDot(live: session.connected, size: 10),
      title: Text(session.host.title),
      subtitle: Text(subtitle),
      trailing: const Icon(Icons.chevron_right),
      onTap: () => _resume(context),
    );
  }
}
