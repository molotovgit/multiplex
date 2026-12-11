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
import '../computers/computer_screen.dart';
import 'hindsight_memory_screen.dart';
import 'hindsight_setup_screen.dart';
import 'inbox_sheet.dart';
import 'pair_screen.dart';
import 'sessions_hub_screen.dart';

/// The AI tab: everything that makes this phone the companion of the
/// user's computers, in the order it is set up and used: one guided flow.
/// The shared AI memory (Hindsight) first, then the computers that use it,
/// then carrying sessions between them, then what the AI needs from the
/// phone.
class AiHomeScreen extends StatefulWidget {
  const AiHomeScreen({super.key});

  @override
  State<AiHomeScreen> createState() => _AiHomeScreenState();
}

class _AiHomeScreenState extends State<AiHomeScreen> {
  @override
  void initState() {
    super.initState();
    // When each computer last synced and whether it uses the memory.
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
    final withAi = computers.where((h) => settings.isMachine(h.id)).toList();
    // What a computer last said, else what was done from here.
    bool usesMemory(String id) =>
        companion.statuses[id]?.usesHindsight(settings.hindsightUrl, settings.hindsightBank) ??
        settings.hindsightMachines.contains(id);
    final memoryEverywhere = withAi.isNotEmpty && withAi.every((h) => usesMemory(h.id));
    final steps = _GetStarted(
      memory: settings.hasHindsight,
      computers: withAi.length,
      memoryEverywhere: memoryEverywhere,
      sessions: settings.hub != SessionsHub.none,
      firstWithoutMemory: withAi.where((h) => !usesMemory(h.id)).firstOrNull,
    );
    return Scaffold(
      appBar: AppBar(title: const Text('AI')),
      body: RefreshIndicator(
        onRefresh: companion.refreshStatuses,
        child: ContentWidth(
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.only(bottom: 96),
            children: [
              if (!steps.allDone) steps,
              if (companion.pending.isNotEmpty) _Waiting(count: companion.pending.length),
              _MemorySection(settings: settings),
              _ComputersSection(
                computers: computers,
                aiOn: settings.isMachine,
                watching: companion.watching,
                statuses: companion.statuses,
                usesMemory: usesMemory,
              ),
              _SessionsSection(settings: settings, companion: companion),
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

/// The first steps, ticked off as they are done: the one guided flow from
/// nothing to every computer sharing the memory.
class _GetStarted extends StatelessWidget {
  const _GetStarted({
    required this.memory,
    required this.computers,
    required this.memoryEverywhere,
    required this.sessions,
    this.firstWithoutMemory,
  });

  /// The Hindsight server is set up in the app.
  final bool memory;

  /// Computers with AI set up.
  final int computers;

  /// Every computer with AI uses the memory (as far as they have said).
  final bool memoryEverywhere;

  /// The sessions hub is set up.
  final bool sessions;

  /// The computer the third step opens.
  final Host? firstWithoutMemory;

  /// Continue work (step 4) is optional: the card goes once the memory is
  /// everywhere, and the step stays in its own section.
  bool get allDone => memory && computers > 0 && memoryEverywhere;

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
                  'One memory for all your AI tools, on every computer. Start work on any computer and carry on from '
                  'another, or answer them from this phone.',
                ),
              ),
              _Step(
                number: 1,
                done: memory,
                title: 'Connect your AI memory',
                subtitle: 'Your Hindsight server: address, API key, bank',
                onTap: () => HindsightSetupScreen.open(context),
              ),
              _Step(
                number: 2,
                done: computers > 0,
                title: 'Add a computer',
                subtitle: 'Scan its QR code; its AI then asks this phone',
                onTap: () => _ComputersSection.pick(context),
              ),
              _Step(
                number: 3,
                done: memoryEverywhere,
                title: 'Use the memory on your computers',
                subtitle: memory && computers > 0
                    ? 'Open each computer and tap "Use Hindsight"'
                    : 'After steps 1 and 2',
                onTap: memory && firstWithoutMemory != null
                    ? () => ComputerScreen.open(context, firstWithoutMemory!)
                    : null,
              ),
              _Step(
                number: 4,
                done: sessions,
                title: 'Continue work across computers',
                subtitle: 'Optional: keep AI sessions on GitHub or your server',
                onTap: () => SessionsHubScreen.open(context),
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

/// The shared AI memory: the Hindsight server, and the memory itself.
class _MemorySection extends StatelessWidget {
  const _MemorySection({required this.settings});

  final CompanionSettings settings;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const SectionHeader('Memory'),
      ListTile(
        leading: const Icon(Icons.psychology_outlined),
        title: const Text('Memory'),
        subtitle: Text(
          settings.hasHindsight ? 'Search, browse and add · bank ${settings.hindsightBank}' : 'Connect your Hindsight server first',
        ),
        trailing: const Icon(Icons.chevron_right),
        enabled: settings.hasHindsight,
        onTap: () => HindsightMemoryScreen.open(context),
      ),
      ListTile(
        leading: const Icon(Icons.dns_outlined),
        title: const Text('Memory server'),
        subtitle: Text(settings.hasHindsight ? 'Hindsight · ${settings.hindsightUrl}' : 'Not set up'),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => HindsightSetupScreen.open(context),
      ),
    ],
  );
}

/// Carrying AI sessions between computers ("Continue work").
class _SessionsSection extends StatelessWidget {
  const _SessionsSection({required this.settings, required this.companion});

  final CompanionSettings settings;
  final CompanionService companion;

  @override
  Widget build(BuildContext context) {
    final hub = switch (settings.hub) {
      SessionsHub.none => 'Not set up',
      SessionsHub.github => 'GitHub · ${settings.repository}',
      SessionsHub.vps => 'Your server · ${settings.hubPath}',
    };
    final ready = settings.hub != SessionsHub.none;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionHeader('Continue work'),
        ListTile(
          leading: const Icon(Icons.cloud_sync_outlined),
          title: const Text('Sessions backup'),
          subtitle: Text(hub),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => SessionsHubScreen.open(context),
        ),
        SwitchListTile(
          secondary: const Icon(Icons.history),
          title: const Text('Sync sessions'),
          subtitle: const Text('Continue an AI session on another computer'),
          value: settings.syncSessions,
          onChanged: ready ? (on) => _save(context, companion, settings.copyWith(syncSessions: on)) : null,
        ),
        ListTile(
          leading: const Icon(Icons.cloud_sync),
          title: const Text('Sync all now'),
          subtitle: const Text('Bring every connected computer in step'),
          enabled: ready && settings.syncSessions,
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
  const _ComputersSection({
    required this.computers,
    required this.aiOn,
    required this.watching,
    this.statuses = const {},
    this.usesMemory,
  });

  final List<Host> computers;

  /// Whether the AI is set up on a computer, by host id.
  final bool Function(String hostId) aiOn;
  final Set<String> watching;

  /// What each computer last reported, by host id.
  final Map<String, AgentStatus> statuses;

  /// Whether a computer's AI tools use the shared memory, by host id.
  final bool Function(String hostId)? usesMemory;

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
              if (aiOn(h.id) && (usesMemory?.call(h.id) ?? false)) 'shares the memory',
              if (statuses[h.id]?.lastSync case final t?) 'synced ${ago(t)}',
            ].join(' · '),
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => ComputerScreen.open(context, h),
        ),
      ListTile(
        leading: const Icon(Icons.add),
        title: const Text('Add a computer'),
        subtitle: const Text('Shares the memory and sessions, sends questions here'),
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
