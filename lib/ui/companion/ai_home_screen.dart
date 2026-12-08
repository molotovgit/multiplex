import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../app/app_scope.dart';
import '../../companion/companion_agent.dart';
import '../../companion/companion_notices.dart';
import '../../companion/companion_scope.dart';
import '../../companion/companion_service.dart';
import '../../companion/companion_settings.dart';
import '../../data/models.dart';
import '../common/widgets.dart';
import '../settings/settings_widgets.dart';
import 'inbox_sheet.dart';
import 'memory_setup_screen.dart';
import '../computers/computer_screen.dart';
import 'pair_screen.dart';
import 'shared_memory_screen.dart';

/// The AI tab: everything that makes this phone the companion of the
/// user's computers, in the order it is set up and used. Memory backup
/// first, then the computers that share it, then what the AI needs from
/// the phone.
class AiHomeScreen extends StatefulWidget {
  const AiHomeScreen({super.key});

  @override
  State<AiHomeScreen> createState() => _AiHomeScreenState();
}

class _AiHomeScreenState extends State<AiHomeScreen> {
  @override
  void initState() {
    super.initState();
    // When each computer last synced, for the computer list.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) CompanionScope.read(context)?.refreshStatuses().ignore();
    });
  }

  @override
  Widget build(BuildContext context) {
    final companion = CompanionScope.maybeOf(context);
    final store = AppScope.watch(context);
    if (companion == null) {
      return const Scaffold(body: Center(child: HelpText('AI is not available on this device.')));
    }
    final settings = store.companion;
    // Every computer, AI set up or not, as on Home: the ones without it
    // say so and open their page to set it up.
    final computers = [
      for (final h in store.hosts)
        if (h.computer || settings.isMachine(h.id)) h,
    ];
    final withAi = computers.where((h) => settings.isMachine(h.id)).length;
    final backedUp = settings.hub != MemoryHub.none;
    return Scaffold(
      appBar: AppBar(title: const Text('AI')),
      body: RefreshIndicator(
        onRefresh: companion.refreshStatuses,
        child: ContentWidth(
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.only(bottom: 96),
            children: [
              if (!backedUp || computers.isEmpty) _GetStarted(backedUp: backedUp, computers: withAi),
              if (companion.pending.isNotEmpty) _Waiting(count: companion.pending.length),
              _MemorySection(settings: settings, companion: companion),
              _ComputersSection(computers: computers, aiOn: settings.isMachine, watching: companion.watching, statuses: companion.statuses),
              _PhoneSection(settings: settings, companion: companion),
            ],
          ),
        ),
      ),
    );
  }
}

/// Saves companion settings and tells every connected computer.
Future<void> _save(BuildContext context, CompanionService companion, CompanionSettings next) async {
  companion.update(next);
  final failed = await companion.pushSettings();
  if (failed > 0 && context.mounted) {
    Toast.show(context, '$failed computer${failed == 1 ? '' : 's'} will get this when connected again');
  }
}

/// The first steps, ticked off as they are done.
class _GetStarted extends StatelessWidget {
  const _GetStarted({required this.backedUp, required this.computers});

  final bool backedUp;
  final int computers;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(SettingsLayout.gutter, 8, SettingsLayout.gutter, 0),
      child: Card(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Text('Your AI, on every computer', style: text.titleMedium),
              ),
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: HelpText(
                  'Your AI tools\' memory is kept in one private place. Start work on any computer and carry on from '
                  'another, or answer them from this phone.',
                ),
              ),
              _Step(
                number: 1,
                done: backedUp,
                title: 'Back up your AI memory',
                subtitle: 'On GitHub or your own server',
                onTap: () => MemorySetupScreen.open(context),
              ),
              _Step(
                number: 2,
                done: computers > 0,
                title: 'Add a computer',
                subtitle: 'Scan its QR code; it shares the memory and asks this phone',
                onTap: () => _ComputersSection.pick(context),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Step extends StatelessWidget {
  const _Step({required this.number, required this.done, required this.title, required this.subtitle, this.onTap});

  final int number;
  final bool done;
  final String title;
  final String subtitle;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ListTile(
      leading: CircleAvatar(
        radius: 14,
        backgroundColor: done ? scheme.primary : scheme.surfaceContainerHighest,
        foregroundColor: done ? scheme.onPrimary : scheme.onSurfaceVariant,
        child: done ? const Icon(Icons.check, size: 16) : Text('$number'),
      ),
      title: Text(title),
      subtitle: Text(done ? 'Done' : subtitle),
      trailing: done || onTap == null ? null : const Icon(Icons.chevron_right),
      onTap: done ? null : onTap,
    );
  }
}

/// Questions and approvals waiting on this phone.
class _Waiting extends StatelessWidget {
  const _Waiting({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(SettingsLayout.gutter, 8, SettingsLayout.gutter, 0),
    child: Card(
      child: ListTile(
        leading: const Icon(Icons.mark_chat_unread_outlined),
        title: const Text('Your AI needs you'),
        subtitle: Text(count == 1 ? 'One question is waiting' : '$count questions are waiting'),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => InboxSheet.open(context),
      ),
    ),
  );
}

class _MemorySection extends StatelessWidget {
  const _MemorySection({required this.settings, required this.companion});

  final CompanionSettings settings;
  final CompanionService companion;

  @override
  Widget build(BuildContext context) {
    final hub = switch (settings.hub) {
      MemoryHub.none => 'Not set up',
      MemoryHub.github => 'GitHub · ${settings.repository}',
      MemoryHub.vps => 'Your server · ${settings.hubPath}',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionHeader('Memory'),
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
          subtitle: const Text('Every computer with AI shares the same memory'),
          value: settings.memorySync,
          onChanged: (on) => _save(context, companion, settings.copyWith(memorySync: on)),
        ),
        SwitchListTile(
          secondary: const Icon(Icons.history),
          title: const Text('Sync sessions'),
          subtitle: const Text('Continue work on another computer'),
          value: settings.syncSessions,
          onChanged: settings.memorySync
              ? (on) => _save(context, companion, settings.copyWith(syncSessions: on))
              : null,
        ),
        ListTile(
          leading: const Icon(Icons.edit_note),
          title: const Text('Shared memory'),
          subtitle: const Text('Notes every AI tool reads, on every computer'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => SharedMemoryScreen.open(context),
        ),
        ListTile(
          leading: const Icon(Icons.cloud_sync),
          title: const Text('Sync all now'),
          subtitle: const Text('Bring every connected computer in step'),
          enabled: settings.memorySync,
          onTap: () => _syncAll(context),
        ),
      ],
    );
  }

  Future<void> _syncAll(BuildContext context) async {
    final count = companion.connectedAgents.length;
    if (count == 0) {
      Toast.show(context, 'No computer with AI is connected');
      return;
    }
    Toast.show(context, 'Syncing $count computer${count == 1 ? '' : 's'}…');
    final result = await companion.syncAll();
    if (!context.mounted) return;
    final synced = result.synced == 1 ? '1 computer' : '${result.synced} computers';
    Toast.show(
      context,
      result.failed.isEmpty
          ? 'Synced $synced'
          : 'Synced ${result.synced} of $count · ${result.failed.first}'
                '${result.failed.length > 1 ? ' (and ${result.failed.length - 1} more)' : ''}',
    );
  }
}

/// The computers that share the memory; each opens its page.
class _ComputersSection extends StatelessWidget {
  const _ComputersSection({required this.computers, required this.aiOn, required this.watching, this.statuses = const {}});

  final List<Host> computers;

  /// Whether the AI is set up on a computer, by host id.
  final bool Function(String hostId) aiOn;
  final Set<String> watching;

  /// What each computer last reported, by host id.
  final Map<String, AgentStatus> statuses;

  /// Adds a computer: by its QR code, or from the saved servers, then
  /// opens its page to set up the AI there.
  static Future<void> pick(BuildContext context) async {
    final store = AppScope.store(context);
    final saved = [
      for (final h in store.hosts)
        if (!store.companion.isMachine(h.id) && !h.computer) h,
    ];
    final choice = await showModalBottomSheet<Object>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(
              leading: const Icon(Icons.qr_code_scanner),
              title: const Text('Scan the computer\'s QR code'),
              subtitle: const Text('Run one line on the computer; nothing to type here'),
              onTap: () => Navigator.pop(context, _scan),
            ),
            if (saved.isNotEmpty) const SectionHeader('Or a saved server'),
            for (final h in saved)
              ListTile(
                leading: const Icon(Icons.computer_outlined),
                title: Text(h.title),
                subtitle: MonoText(h.target),
                onTap: () => Navigator.pop(context, h),
              ),
          ],
        ),
      ),
    );
    if (!context.mounted) return;
    if (identical(choice, _scan)) return PairScreen.openThenComputer(context);
    if (choice is Host) await ComputerScreen.open(context, choice);
  }

  static const _scan = Object();

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const SectionHeader('Computers'),
      for (final h in computers)
        ListTile(
          leading: Icon(watching.contains(h.id) ? Icons.computer : Icons.computer_outlined),
          title: Text(h.title),
          subtitle: Text(
            [
              if (!aiOn(h.id))
                'AI not set up'
              else
                watching.contains(h.id) ? 'Connected · asks this phone' : 'Not connected',
              if (statuses[h.id]?.lastSync case final t?) 'synced ${ago(t)}',
            ].join(' · '),
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => ComputerScreen.open(context, h),
        ),
      ListTile(
        leading: const Icon(Icons.add),
        title: const Text('Add a computer'),
        subtitle: const Text('Shares the memory, sends questions here'),
        onTap: () => pick(context),
      ),
    ],
  );
}

class _PhoneSection extends StatelessWidget {
  const _PhoneSection({required this.settings, required this.companion});

  final CompanionSettings settings;
  final CompanionService companion;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const SectionHeader('This phone'),
      ChoiceTile<RelayMode>(
        icon: Icons.smart_toy_outlined,
        title: 'Answer from the phone',
        description: 'When questions, permission prompts and sudo come to this phone.',
        value: settings.relay,
        options: [for (final m in RelayMode.values) ChoiceOption(m, m.label)],
        fallbackLabel: (m) => m.label,
        onChanged: (mode) => _save(context, companion, settings.copyWith(relay: mode)),
      ),
      if (defaultTargetPlatform == TargetPlatform.android)
        ListTile(
          leading: const Icon(Icons.music_note_outlined),
          title: const Text('Notification sound'),
          subtitle: const Text('The sound when your AI needs you. Only Multiplex changes; other apps keep theirs.'),
          trailing: const Icon(Icons.open_in_new),
          onTap: () => PhoneNoticePlatform().openSoundSettings(),
        ),
    ],
  );
}
