import 'package:flutter/material.dart';

import '../../companion/companion_scope.dart';
import '../../companion/companion_settings.dart';
import '../home/home_shell.dart';
import '../common/widgets.dart';

/// Settings › AI memory: a way back to the AI tab, where everything about
/// memory, computers and answering the AI lives in one place.
class CompanionSettingsSection extends StatelessWidget {
  const CompanionSettingsSection({super.key, required this.settings});

  final CompanionSettings settings;

  @override
  Widget build(BuildContext context) {
    if (CompanionScope.maybeOf(context) == null) return const SizedBox.shrink();
    final hub = switch (settings.hub) {
      MemoryHub.none => 'Memory backup not set up',
      MemoryHub.github => 'Memory on GitHub · ${settings.repository}',
      MemoryHub.vps => 'Memory on your server · ${settings.hubPath}',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionHeader('AI memory'),
        ListTile(
          leading: const Icon(Icons.auto_awesome_outlined),
          title: const Text('Memory, computers and answers'),
          subtitle: Text('$hub · on the AI tab'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => HomeShell.showAi(context),
        ),
      ],
    );
  }
}
