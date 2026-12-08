import 'package:flutter/material.dart';

import '../../app/app_scope.dart';
import '../../companion/companion_scope.dart';
import '../../data/models.dart';
import '../companion/companion_panel.dart';
import '../companion/continue_work_screen.dart';
import '../hosts/host_connector.dart';

/// The AI part of a computer's page. With a connection it is the whole
/// [CompanionPanel]; without one, what is known (set up or not, the last
/// sync) and a Connect button, so the page opens at once either way.
class ComputerAiSection extends StatelessWidget {
  const ComputerAiSection({super.key, required this.host});

  final Host host;

  @override
  Widget build(BuildContext context) {
    final companion = CompanionScope.maybeOf(context);
    if (companion == null) return const SizedBox.shrink();
    final session = AppScope.sessions(context).sessionFor(host.id);
    if (session != null) {
      return CompanionPanel(
        // A new connection starts the panel afresh.
        key: ObjectKey(session),
        host: host,
        agent: companion.agentFor(session),
        enroll: () => companion.enroll(session),
        remove: () => companion.remove(session),
        continueWork: (agent) => ContinueWorkScreen.open(context, session, agent),
      );
    }
    final setUp = AppScope.watch(context).companion.isMachine(host.id);
    final status = companion.statuses[host.id];
    return ListTile(
      leading: const Icon(Icons.smart_toy_outlined),
      title: Text(setUp ? 'AI is set up here' : 'AI is not set up here'),
      subtitle: Text(
        setUp && status != null
            ? '${status.syncLabel()}. Connect to see running AIs and change things.'
            : 'Connect to ${setUp ? 'see running AIs and change things' : 'set it up'}.',
      ),
      trailing: FilledButton.tonal(onPressed: () => HostConnector.connect(context, host), child: const Text('Connect')),
    );
  }
}
