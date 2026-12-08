import 'package:flutter/material.dart';

import '../../app/app_motion.dart';
import '../../app/app_scope.dart';
import '../../data/models.dart';
import '../common/widgets.dart';
import '../hosts/host_editor_screen.dart';

/// Asks which saved host to use, in a bottom sheet.
abstract final class HostPicker {
  /// Returns the chosen host, or null if the sheet was closed.
  static Future<Host?> pick(BuildContext context, {required String title}) {
    return showModalBottomSheet<Host>(
      context: context,
      sheetAnimationStyle: AppMotion.of(context).sheet,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (context) => HostPickerSheet(title: title),
    );
  }
}

/// The list of saved hosts; tapping one closes the sheet with it.
class HostPickerSheet extends StatelessWidget {
  const HostPickerSheet({super.key, required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    final hosts = [...AppScope.store(context).hosts]..sort((a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()));
    // The sheet only keeps clear of the top; SafeArea keeps the list clear
    // of the gesture bar at the bottom.
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.7),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(title, style: Theme.of(context).textTheme.titleLarge),
            ),
            if (hosts.isEmpty)
              EmptyState(
                icon: Icons.dns_outlined,
                title: 'Nothing saved yet',
                message: 'Pair a computer or add a server, then choose it here.',
                actionLabel: 'Add an SSH server',
                onAction: () {
                  final navigator = Navigator.of(context)..pop();
                  navigator.push(MaterialPageRoute<void>(builder: (_) => const HostEditorScreen()));
                },
              )
            else
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  padding: const EdgeInsets.only(bottom: 16),
                  children: [
                    // Computers and servers apart, as on Home.
                    for (final (name, group) in [('Computers', hosts.where((h) => h.computer)), ('Servers', hosts.where((h) => !h.computer))])
                      if (group.isNotEmpty) ...[
                        SectionHeader(name),
                        for (final h in group) HostChoiceTile(key: ValueKey(h.id), host: h),
                      ],
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// One computer or server in the picker. The dot shows whether it is already connected.
class HostChoiceTile extends StatelessWidget {
  const HostChoiceTile({super.key, required this.host});

  final Host host;

  @override
  Widget build(BuildContext context) {
    final connected = AppScope.sessions(context).sessionFor(host.id) != null;
    return ListTile(
      leading: StatusDot(live: connected, size: 12),
      title: Text(host.title),
      subtitle: MonoText(host.target, maxLines: 1),
      onTap: () => Navigator.pop(context, host),
    );
  }
}
