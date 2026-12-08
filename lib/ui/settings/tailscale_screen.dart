import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app/app_scope.dart';
import '../../app/theme.dart';
import '../../data/models.dart';
import '../../data/vault_store.dart';
import '../../sessions/tailscale_node.dart';
import '../../src/rust/api/tailscale_types.dart';
import '../common/widgets.dart';
import '../computers/computer_screen.dart';
import '../hosts/host_connector.dart';
import '../hosts/host_editor_screen.dart';
import 'settings_widgets.dart';

/// Tailscale, built into Multiplex: sign in once, then reach your devices
/// from anywhere (no VPN app needed). Shows each device and whether the
/// phone reaches it directly (fastest) or through a Tailscale relay.
class TailscaleScreen extends StatefulWidget {
  const TailscaleScreen({super.key});

  @override
  State<TailscaleScreen> createState() => _TailscaleScreenState();
}

class _TailscaleScreenState extends State<TailscaleScreen> {
  final node = TailscaleNode.instance;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    node.addListener(_changed);
    node.watch();
    if (node.available) node.ensureStarted().ignore();
  }

  @override
  void dispose() {
    node.removeListener(_changed);
    node.unwatch();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  Future<void> _signIn() async {
    setState(() => _busy = true);
    try {
      final url = await node.startSignIn();
      if (url != null) await launchUrl(url, mode: LaunchMode.externalApplication);
    } catch (e) {
      if (mounted) Toast.show(context, 'Could not start signing in: ${TailscaleNode.clean(e)}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _signOut() async {
    final ok = await Confirm.ask(
      context,
      title: 'Sign out of Tailscale?',
      message: 'Computers and servers reached through Tailscale cannot be reached from this phone until you sign in again.',
      action: 'Sign out',
    );
    if (!ok) return;
    await node.signOut();
  }

  /// The saved computer or server [device] is, if any: a paired computer
  /// by its tailnet name, a server by the address it was saved with.
  Host? _savedFor(TailscaleDevice device) => AppScope.store(context).hosts
      .where((h) => (h.computer && h.tailscaleName == device.name) || (h.viaTailscale && (h.address == device.name || h.address == device.dnsName)))
      .firstOrNull;

  /// A saved computer opens its page and a saved server its terminal; an
  /// unknown device is added as a server.
  void _open(TailscaleDevice device) {
    final saved = _savedFor(device);
    if (saved == null) {
      final draft = Host(id: VaultStore.newId(), label: device.name, address: device.name, viaTailscale: true, authMode: AuthMode.key);
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => HostEditorScreen(draft: draft)));
    } else if (saved.computer) {
      ComputerScreen.open(context, saved);
    } else {
      HostConnector.openTerminal(context, saved);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppColorsTheme.of(context);
    final text = Theme.of(context).textTheme;
    final st = node.status;
    final devices = [...?st?.devices]..sort((a, b) => (b.online ? 1 : 0) - (a.online ? 1 : 0));
    return Scaffold(
      appBar: AppBar(title: const Text('Tailscale')),
      body: ContentWidth(
        child: ListView(
          padding: const EdgeInsets.all(SettingsLayout.gutter),
          children: [
            if (!node.available)
              const NoticeBox(tone: NoticeTone.warning, text: 'This build of Multiplex does not include Tailscale.')
            else ...[
              _StatusCard(node: node, busy: _busy, onSignIn: _signIn, onSignOut: _signOut),
              if (node.problem != null) ...[const SizedBox(height: 12), NoticeBox(tone: NoticeTone.error, text: node.problem!)],
              if (node.running) ...[
                const SectionHeader('Your devices'),
                if (devices.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Text('No other devices on this tailnet yet.', style: text.bodyMedium?.copyWith(color: colors.muted)),
                  ),
                for (final d in devices) _DeviceTile(device: d, saved: _savedFor(d), onTap: () => _open(d)),
                const SizedBox(height: 8),
                const HelpText(
                  'Direct means the phone talks to the device peer to peer, the fastest way. '
                  'Relay means a Tailscale server passes the traffic on, which adds delay; '
                  'it turns direct by itself when the networks allow it.',
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }

}

class _StatusCard extends StatelessWidget {
  const _StatusCard({required this.node, required this.busy, required this.onSignIn, required this.onSignOut});

  final TailscaleNode node;
  final bool busy;
  final VoidCallback onSignIn;
  final VoidCallback onSignOut;

  @override
  Widget build(BuildContext context) {
    final colors = AppColorsTheme.of(context);
    final text = Theme.of(context).textTheme;
    final st = node.status;
    final me = st?.thisDevice;
    final (title, detail) = switch (st?.state) {
      'Running' => ('Connected', [if (st!.user.isNotEmpty) st.user, if (st.tailnet.isNotEmpty) st.tailnet].join(' · ')),
      'NeedsLogin' => ('Not signed in', 'Sign in with your Tailscale account to reach your devices from anywhere.'),
      'NeedsMachineAuth' => ('Waiting for approval', 'An admin of the tailnet has to approve this phone.'),
      'Starting' => ('Connecting…', ''),
      'Stopped' => ('Stopped', ''),
      _ => ('Starting…', ''),
    };
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                StatusDot(live: node.running),
                const SizedBox(width: 10),
                Expanded(child: Text(title, style: text.titleMedium)),
              ],
            ),
            if (detail.isNotEmpty) ...[const SizedBox(height: 6), Text(detail, style: text.bodyMedium?.copyWith(color: colors.muted))],
            if (me != null && node.running) ...[
              const SizedBox(height: 6),
              MonoText('${me.name} · ${me.ips.firstOrNull ?? ''}', style: text.bodySmall?.copyWith(color: colors.muted)),
            ],
            const SizedBox(height: 14),
            if (node.running)
              OutlinedButton.icon(onPressed: onSignOut, icon: const Icon(Icons.logout), label: const Text('Sign out'))
            else
              FilledButton.icon(
                onPressed: busy ? null : onSignIn,
                icon: busy ? const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.login),
                label: const Text('Sign in to Tailscale'),
              ),
          ],
        ),
      ),
    );
  }
}

class _DeviceTile extends StatelessWidget {
  const _DeviceTile({required this.device, required this.saved, required this.onTap});

  final TailscaleDevice device;

  /// The computer or server this device is saved as, if it is.
  final Host? saved;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = AppColorsTheme.of(context);
    final path = !device.online ? 'Offline' : (device.direct ? 'Direct' : (device.relay.isEmpty ? 'Not yet used' : 'Relay ${device.relay}'));
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Icon(_iconFor(device.os), color: device.online ? colors.text : colors.muted),
      title: Text(device.name),
      subtitle: Text(
        [
          device.ips.firstOrNull ?? '',
          device.os.isEmpty ? 'device' : device.os,
          path,
          if (saved case final h?) h.computer ? 'your computer' : 'saved server',
        ].join(' · '),
      ),
      trailing: saved == null ? TextButton(onPressed: onTap, child: const Text('Add as server')) : const Icon(Icons.chevron_right),
      onTap: onTap,
    );
  }

  static IconData _iconFor(String os) => switch (os.toLowerCase()) {
    'linux' => Icons.computer,
    'macos' => Icons.laptop_mac,
    'windows' => Icons.laptop_windows,
    'android' => Icons.phone_android,
    'ios' => Icons.phone_iphone,
    _ => Icons.devices_other,
  };
}
