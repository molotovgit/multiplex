import 'package:flutter/material.dart';

import '../../app/app_icons.dart';
import '../../app/app_scope.dart';
import '../../app/theme.dart';
import '../../sessions/session_manager.dart';
import '../../src/rust/api/ssh_types.dart';
import '../common/widgets.dart';
import '../computers/computer_screen.dart';
import '../files/files_screen.dart';
import '../hosts/host_connector.dart';
import '../terminal/terminal_screen.dart';
import '../tunnels/tunnels_screen.dart';
import 'broadcast_sheet.dart';
import 'recordings_screen.dart';
import 'terminal_thumbnail.dart';

/// Everything that is open right now: connections with their terminals
/// and tunnels.
class SessionsScreen extends StatelessWidget {
  const SessionsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final sessions = AppScope.sessions(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Sessions'),
        actions: [
          IconButton(
            tooltip: 'Recordings',
            icon: const Icon(Icons.video_library_outlined),
            onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const RecordingsScreen())),
          ),
          ListenableBuilder(
            listenable: sessions,
            builder: (context, _) {
              final open = sessions.terminals.where((t) => !t.ended).length;
              if (open < 2) return const SizedBox.shrink();
              final on = sessions.broadcast.on;
              return TextButton.icon(
                onPressed: () => BroadcastSheet.show(context),
                icon: Icon(on ? Icons.podcasts : Icons.podcasts_outlined),
                label: Text(on ? 'Broadcasting' : 'Broadcast'),
              );
            },
          ),
        ],
      ),
      body: ListenableBuilder(
        listenable: sessions,
        builder: (context, _) {
          final open = sessions.sessions;
          if (open.isEmpty) {
            return const EmptyState(
              icon: Icons.terminal,
              title: 'Nothing open',
              message:
                  'Open a computer or server on Home. Its terminals, file browser and tunnels show up here '
                  'and keep running while you switch screens.',
            );
          }
          return Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 840),
              child: ListView.separated(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
                itemCount: open.length,
                separatorBuilder: (_, _) => const SizedBox(height: 12),
                itemBuilder: (context, i) => _SessionCard(session: open[i]),
              ),
            ),
          );
        },
      ),
    );
  }
}

/// How the connection's keys were agreed, for the session details, for
/// example `Key exchange: mlkem768x25519-sha256 · post-quantum`. Null when
/// the connection did not report it.
String? keyExchangeLabel(SessionInfo info) {
  if (info.kex.isEmpty) return null;
  return 'Key exchange: ${info.kex}${info.postQuantum ? ' · post-quantum' : ''}';
}

class _SessionCard extends StatelessWidget {
  const _SessionCard({required this.session});

  final LiveSession session;

  void _open(BuildContext context, Widget page) => Navigator.of(context).push(MaterialPageRoute(builder: (_) => page));

  Future<void> _disconnect(BuildContext context) async {
    final ok = await Confirm.ask(
      context,
      title: 'Disconnect from ${session.host.title}?',
      message: 'All terminals and tunnels on this connection will close.',
      action: 'Disconnect',
    );
    if (ok && context.mounted) await AppScope.sessions(context).disconnect(session);
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppColorsTheme.of(context);
    final text = Theme.of(context).textTheme;
    final connected = session.connected;
    final since = TimeOfDay.fromDateTime(session.startedAt).format(context);
    final info = session.ssh.info();
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                StatusDot(live: connected),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(session.host.title, style: text.titleMedium),
                      MonoText(
                        '${session.host.target}${info.via == null ? '' : '  via ${info.via}'}',
                        style: text.bodySmall?.copyWith(color: colors.muted),
                        maxLines: 1,
                      ),
                      if (keyExchangeLabel(info) case final kex?)
                        MonoText(kex, style: text.bodySmall?.copyWith(color: colors.muted), maxLines: 1),
                    ],
                  ),
                ),
                Text(
                  connected ? 'Since $since' : (session.reconnecting ? 'Reconnecting…' : 'Disconnected'),
                  style: text.bodySmall?.copyWith(color: connected || session.reconnecting ? colors.muted : colors.danger),
                ),
              ],
            ),
            const SizedBox(height: 8),
            for (final terminal in session.terminals)
              Padding(
                padding: const EdgeInsets.only(right: 8, bottom: 8),
                child: Semantics(
                  button: true,
                  label: 'Open terminal ${terminal.title}',
                  child: InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: () => TerminalScreen.open(context, session, terminal),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // A live picture of the screen, like a window preview.
                        ExcludeSemantics(child: TerminalThumbnail(controller: terminal)),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(4, 6, 4, 2),
                          child: Row(
                            children: [
                              Icon(Icons.terminal, size: 18, color: terminal.ended ? colors.muted : colors.accent),
                              const SizedBox(width: 8),
                              Expanded(child: Text(terminal.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: text.bodyMedium)),
                              if (terminal.ended)
                                Flexible(
                                  child: Text(terminal.endReason ?? 'Ended', maxLines: 1, overflow: TextOverflow.ellipsis, style: text.bodySmall?.copyWith(color: colors.muted)),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            if (session.tunnels.isNotEmpty)
              ListTile(
                dense: true,
                contentPadding: const EdgeInsets.only(left: 20),
                leading: Icon(Icons.swap_horiz, color: colors.live),
                title: Text(session.tunnels.length == 1 ? '1 tunnel running' : '${session.tunnels.length} tunnels running'),
                onTap: () => _open(context, TunnelsScreen(host: session.host)),
              ),
            Wrap(
              spacing: 4,
              children: [
                if (!connected && !session.reconnecting)
                  TextButton.icon(
                    onPressed: () => HostConnector.reconnect(context, session),
                    icon: const Icon(Icons.refresh),
                    label: const Text('Reconnect'),
                  ),
                TextButton.icon(
                  onPressed: () => TerminalScreen.openNew(context, session),
                  icon: const Icon(Icons.add),
                  label: const Text('Terminal'),
                ),
                // A computer's desktop, files and the rest are on its page.
                if (session.host.computer)
                  TextButton.icon(
                    onPressed: () => ComputerScreen.open(context, session.host),
                    icon: const Icon(Icons.computer_outlined),
                    label: const Text('Computer page'),
                  )
                else ...[
                  TextButton.icon(
                    onPressed: () => _open(context, FilesScreen(session: session)),
                    icon: const AppIcon(AppIcons.folder),
                    label: const Text('Files'),
                  ),
                  TextButton.icon(
                    onPressed: () => _open(context, TunnelsScreen(host: session.host)),
                    icon: const Icon(Icons.swap_horiz),
                    label: const Text('Tunnels'),
                  ),
                ],
                TextButton.icon(
                  onPressed: () => _disconnect(context),
                  style: TextButton.styleFrom(foregroundColor: colors.danger),
                  icon: const Icon(Icons.link_off),
                  label: const Text('Disconnect'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
