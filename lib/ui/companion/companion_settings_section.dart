import 'package:flutter/material.dart';

import '../../companion/companion_scope.dart';
import '../../companion/companion_settings.dart';
import '../common/widgets.dart';
import '../settings/settings_widgets.dart';
import 'memory_setup_screen.dart';

/// Settings › Claude memory: where memory is kept, whether it syncs, and
/// when Claude's questions come to the phone. Changes reach every connected
/// companion computer at once.
class CompanionSettingsSection extends StatelessWidget {
  const CompanionSettingsSection({super.key, required this.settings});

  final CompanionSettings settings;

  @override
  Widget build(BuildContext context) {
    final companion = CompanionScope.maybeOf(context);
    if (companion == null) return const SizedBox.shrink();
    Future<void> save(CompanionSettings next) async {
      companion.update(next);
      final failed = await companion.pushSettings();
      if (failed > 0 && context.mounted) {
        Toast.show(context, '$failed computer${failed == 1 ? '' : 's'} will get this when connected again');
      }
    }

    final hub = switch (settings.hub) {
      MemoryHub.none => 'Not set up',
      MemoryHub.github => 'GitHub · ${settings.repository}',
      MemoryHub.vps => 'Your server · ${settings.hubPath}',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionHeader('Claude memory'),
        ListTile(
          leading: const Icon(Icons.cloud_sync_outlined),
          title: const Text('Memory backup'),
          subtitle: Text(hub),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => MemorySetupScreen.open(context),
        ),
        SwitchListTile(
          secondary: const Icon(Icons.sync),
          title: const Text('Sync memory'),
          subtitle: const Text('Every companion computer shares Claude\'s memory'),
          value: settings.memorySync,
          onChanged: (on) => save(settings.copyWith(memorySync: on)),
        ),
        SwitchListTile(
          secondary: const Icon(Icons.history),
          title: const Text('Sync sessions'),
          subtitle: const Text('Continue Claude\'s work on another computer'),
          value: settings.syncSessions,
          onChanged: settings.memorySync ? (on) => save(settings.copyWith(syncSessions: on)) : null,
        ),
        ChoiceTile<RelayMode>(
          icon: Icons.smart_toy_outlined,
          title: 'Answer Claude from the phone',
          description: 'When Claude\'s questions, permission prompts and sudo come to this phone.',
          value: settings.relay,
          options: [for (final m in RelayMode.values) ChoiceOption(m, m.label)],
          fallbackLabel: (m) => m.label,
          onChanged: (mode) => save(settings.copyWith(relay: mode)),
        ),
      ],
    );
  }
}
