import 'dart:async';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app/app_scope.dart';
import '../../app/theme.dart';
import '../../companion/companion_scope.dart';
import '../../companion/companion_settings.dart';
import '../../companion/github_sign_in.dart';
import '../../data/models.dart';
import '../../data/vault_store.dart';
import '../../src/rust/api/keys.dart' show KeyKind;
import '../common/widgets.dart';
import '../hosts/host_connector.dart';
import '../hosts/host_editor_screen.dart';
import '../keys/key_tools.dart';
import '../settings/settings_widgets.dart';
import 'github_sign_in_dialog.dart';

/// Where Claude's memory is backed up and shared between computers: a
/// private GitHub repository or one of the user's servers. Shown once on
/// first start, and again from Settings.
class MemorySetupScreen extends StatefulWidget {
  const MemorySetupScreen({super.key, this.keys = const NativeKeyTools(), this.firstRun = false, this.gitHub});

  final KeyTools keys;

  /// Signs in to GitHub to make the repository; null uses the real one when
  /// this build has a GitHub client ID.
  final GitHubSignIn? gitHub;

  /// Shown on first start: "Not now" is offered and leads into the app.
  final bool firstRun;

  static Future<void> open(BuildContext context, {bool firstRun = false}) => Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => MemorySetupScreen(firstRun: firstRun),
      fullscreenDialog: firstRun,
    ),
  );

  @override
  State<MemorySetupScreen> createState() => _MemorySetupScreenState();
}

class _MemorySetupScreenState extends State<MemorySetupScreen> {
  late final VaultStore _store = AppScope.store(context);
  late CompanionSettings _draft = _store.companion;
  late final _repo = TextEditingController(text: _draft.repository);
  late final _path = TextEditingController(text: _draft.hubPath);
  late MemoryHub _hub = _draft.hub == MemoryHub.none ? MemoryHub.github : _draft.hub;
  bool _busy = false;
  String? _error;

  /// The hub was prepared (server) or the key shown (GitHub).
  /// The backup is ready to save: the key was shown, or it was set up
  /// before and nothing has changed since.
  late bool _keyShown = switch (_draft.hub) {
    MemoryHub.github => _draft.repository.isNotEmpty && _draft.syncKeyId != null,
    MemoryHub.vps => _draft.hubHostId != null && _draft.hubPath.isNotEmpty,
    MemoryHub.none => false,
  };

  /// Editing where the memory goes asks to confirm it again.
  void _changed(String _) {
    if (_keyShown) setState(() => _keyShown = false);
  }

  /// The repository was made and given the key by signing in to GitHub.
  bool _keyAdded = false;

  bool get _canSignIn => widget.gitHub != null || GitHubSignIn.available;

  @override
  void dispose() {
    _repo.dispose();
    _path.dispose();
    super.dispose();
  }

  StoredKey? get _syncKey => _store.keys.where((k) => k.id == _draft.syncKeyId).firstOrNull;

  /// The key every computer uses for the hub, made once.
  Future<StoredKey> _ensureKey() async {
    final existing = _syncKey;
    if (existing != null) return existing;
    final info = await widget.keys.generate(KeyKind.ed25519, comment: 'multiplex-memory');
    final key = StoredKey(
      id: VaultStore.newId(),
      name: 'AI memory sync',
      privatePem: info.privatePem,
      publicOpenssh: info.publicOpenssh,
      fingerprint: info.fingerprint,
      algorithm: info.algorithm,
      encrypted: false,
      createdAt: DateTime.now(),
    );
    _store.saveKey(key);
    _draft = _draft.copyWith(syncKeyId: () => key.id);
    return key;
  }

  Future<void> _run(Future<void> Function() step) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await step();
    } catch (e) {
      if (mounted) setState(() => _error = e is KeyProblem ? e.detail : '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _continueGitHub() => _run(() async {
    final repo = CompanionSettings.repositoryFrom(_repo.text);
    if (!CompanionSettings.validRepository(repo)) {
      throw const _Problem('Enter the repository as owner/name, for example me/claude-memory');
    }
    _repo.text = repo;
    await _ensureKey();
    _draft = _draft.copyWith(hub: MemoryHub.github, repository: repo);
    setState(() => _keyShown = true);
  });

  Future<void> _signInGitHub() => _run(() async {
    final key = await _ensureKey();
    if (!mounted) return;
    final repo = await GitHubSignInDialog.run(context, publicKey: key.publicOpenssh, signIn: widget.gitHub);
    if (repo == null) return;
    _repo.text = repo;
    _draft = _draft.copyWith(hub: MemoryHub.github, repository: repo);
    if (mounted) {
      setState(() {
        _keyShown = true;
        _keyAdded = true;
      });
    }
  });

  Future<void> _prepareServer() => _run(() async {
    final host = _store.host(_draft.hubHostId);
    if (host == null) throw const _Problem('Pick the server that keeps the memory');
    final path = _path.text.trim();
    if (path.isEmpty || path.contains(RegExp(r'\s'))) throw const _Problem('Enter a folder without spaces');
    final companion = CompanionScope.read(context);
    if (companion == null) throw const _Problem('AI is not available on this device');
    final session = await HostConnector.connect(context, host);
    if (session == null) throw _Problem('Not connected to ${host.title}');
    final key = await _ensureKey();
    _draft = _draft.copyWith(hub: MemoryHub.vps, hubPath: path);
    _store.updateCompanion(_draft);
    await companion.prepareHub(session, key);
    if (mounted) setState(() => _keyShown = true);
  });

  void _finish({bool skip = false}) {
    _store.updateCompanion(skip ? _store.companion.copyWith(onboarded: true) : _draft.copyWith(onboarded: true));
    final companion = CompanionScope.read(context);
    Navigator.of(context).pop();
    if (skip) return;
    // Computers set up before the backup existed learn where it is now.
    final computers = _store.companion.machines.isNotEmpty;
    if (computers) unawaited(companion?.pushSettings());
    Toast.show(
      context,
      computers
          ? 'Memory backup is set. Your computers start syncing now.'
          : 'Memory backup is set. Now add a computer on the AI tab.',
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppColorsTheme.of(context);
    final text = Theme.of(context).textTheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('AI memory'),
        actions: [if (widget.firstRun) TextButton(onPressed: () => _finish(skip: true), child: const Text('Not now'))],
      ),
      body: ContentWidth(
        child: ListView(
          padding: const EdgeInsets.all(SettingsLayout.gutter),
          children: [
            Text('Your AI, on every computer', style: text.headlineSmall),
            const SizedBox(height: 8),
            const HelpText(
              'Multiplex keeps your AI tools\' memory, skills and sessions in one private place. Every computer you add '
              'picks it up, so you can start work on one machine and carry on from another, or from this phone.',
            ),
            const SizedBox(height: 20),
            Text('Keep it in', style: text.titleSmall),
            const SizedBox(height: 8),
            SegmentedButton<MemoryHub>(
              segments: const [
                ButtonSegment(value: MemoryHub.github, icon: Icon(Icons.cloud_outlined), label: Text('GitHub')),
                ButtonSegment(value: MemoryHub.vps, icon: Icon(Icons.dns_outlined), label: Text('Your server')),
              ],
              selected: {_hub},
              onSelectionChanged: _busy
                  ? null
                  : (pick) => setState(() {
                      _hub = pick.first;
                      _keyShown = false;
                      _error = null;
                    }),
            ),
            const SizedBox(height: 16),
            if (_hub == MemoryHub.github) ..._githubStep(colors) else ..._serverStep(),
            if (_error != null) ...[const SizedBox(height: 12), NoticeBox(tone: NoticeTone.error, text: _error!)],
            if (_busy) ...[const SizedBox(height: 12), const BusyNote('Working…')],
            const SizedBox(height: 24),
            FilledButton(onPressed: _busy || !_keyShown ? null : _finish, child: const Text('Done')),
          ],
        ),
      ),
    );
  }

  List<Widget> _githubStep(AppColors colors) {
    final key = _syncKey;
    if (_keyAdded) {
      return [
        NoticeBox(
          tone: NoticeTone.success,
          text: 'The private repository ${_draft.repository} is ready, with a key that reaches only it.',
        ),
      ];
    }
    return [
      if (_canSignIn) ...[
        const HelpText('Sign in once and Multiplex makes a private repository for the memory.'),
        const SizedBox(height: 12),
        FilledButton.icon(
          icon: const Icon(Icons.login),
          label: const Text('Sign in with GitHub'),
          onPressed: _busy ? null : _signInGitHub,
        ),
        const SizedBox(height: 20),
        const HelpText('Or use a private repository you made yourself:'),
      ] else
        const HelpText('Create a private repository on GitHub first, then enter it here.'),
      const SizedBox(height: 12),
      TextField(
        controller: _repo,
        enabled: !_busy,
        autocorrect: false,
        decoration: const InputDecoration(labelText: 'Repository', hintText: 'owner/claude-memory'),
        onChanged: _changed,
        onSubmitted: (_) => _continueGitHub(),
      ),
      const SizedBox(height: 12),
      if (!_keyShown)
        FilledButton.tonal(onPressed: _busy ? null : _continueGitHub, child: const Text('Continue'))
      else if (key != null) ...[
        const NoticeBox(
          tone: NoticeTone.info,
          title: 'Add this deploy key on GitHub',
          text:
              'In the repository: Settings › Deploy keys › Add deploy key. Paste the key and tick "Allow write '
              'access", so computers can share memory.',
        ),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(color: colors.raised, borderRadius: BorderRadius.circular(10)),
          child: MonoText(key.publicOpenssh, selectable: true),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          children: [
            OutlinedButton.icon(
              icon: const Icon(Icons.copy),
              label: const Text('Copy key'),
              onPressed: () => Toast.copy(context, key.publicOpenssh, what: 'Key copied'),
            ),
            OutlinedButton.icon(
              icon: const Icon(Icons.open_in_new),
              label: const Text('Open GitHub'),
              onPressed: () => launchUrl(
                Uri.parse('https://github.com/${_draft.repository}/settings/keys/new'),
                mode: LaunchMode.externalApplication,
              ),
            ),
          ],
        ),
      ],
    ];
  }

  List<Widget> _serverStep() {
    final hosts = _store.hosts;
    if (hosts.isEmpty) {
      return [
        const HelpText('Add the server that will keep the memory first.'),
        const SizedBox(height: 12),
        FilledButton.tonalIcon(
          onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const HostEditorScreen())),
          icon: const Icon(Icons.dns_outlined),
          label: const Text('Add an SSH server'),
        ),
      ];
    }
    return [
      const HelpText(
        'The memory is kept in a git repository on this server. Computers reach it with a key that '
        'can only use git there.',
      ),
      const SizedBox(height: 12),
      DropdownButtonFormField<String>(
        initialValue: hosts.any((h) => h.id == _draft.hubHostId) ? _draft.hubHostId : null,
        decoration: const InputDecoration(labelText: 'Server'),
        items: [for (final h in hosts) DropdownMenuItem(value: h.id, child: Text(h.title))],
        onChanged: _busy
            ? null
            : (id) => setState(() {
                _draft = _draft.copyWith(hubHostId: () => id);
                _keyShown = false;
              }),
      ),
      const SizedBox(height: 12),
      TextField(
        controller: _path,
        enabled: !_busy,
        autocorrect: false,
        decoration: const InputDecoration(labelText: 'Folder on the server'),
        onChanged: _changed,
      ),
      const SizedBox(height: 12),
      if (_keyShown)
        const NoticeBox(tone: NoticeTone.success, text: 'The server is ready to keep your AI memory.')
      else
        FilledButton.tonal(onPressed: _busy ? null : _prepareServer, child: const Text('Prepare server')),
    ];
  }
}

/// A step that cannot go on, with the reason shown to the user.
class _Problem implements Exception {
  const _Problem(this.message);

  final String message;

  @override
  String toString() => message;
}
