import 'package:flutter/material.dart';

import '../../app/lock_gate.dart';
import '../../app/theme.dart';
import '../../companion/companion_agent.dart';
import '../../companion/memory_history.dart';
import '../common/widgets.dart';
import '../settings/settings_widgets.dart';

/// Every saved version of the AI memory, newest first and grouped by day.
/// A version can be looked at file by file and brought back.
class MemoryHistoryScreen extends StatefulWidget {
  const MemoryHistoryScreen({
    super.key,
    required this.agent,
    required this.machineName,
    this.unlock = const DeviceUnlock(),
  });

  final CompanionAgent agent;

  /// The computer the phone asks, to tell its own versions apart.
  final String machineName;
  final DeviceUnlock unlock;

  static Future<void> open(BuildContext context, CompanionAgent agent, String machineName) => Navigator.of(context)
      .push(
        MaterialPageRoute<void>(
          builder: (_) => MemoryHistoryScreen(agent: agent, machineName: machineName),
        ),
      );

  @override
  State<MemoryHistoryScreen> createState() => _MemoryHistoryScreenState();
}

class _MemoryHistoryScreenState extends State<MemoryHistoryScreen> {
  List<MemoryVersion>? _versions;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final versions = await widget.agent.history();
      if (mounted) {
        setState(() {
          _versions = versions;
          _error = null;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  Future<void> _open(MemoryVersion version) async {
    final restored = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => MemoryVersionScreen(
          agent: widget.agent,
          version: version,
          latest: identical(version, _versions?.first),
          unlock: widget.unlock,
        ),
      ),
    );
    if (restored == true) await _load();
  }

  @override
  Widget build(BuildContext context) {
    final versions = _versions;
    return Scaffold(
      appBar: AppBar(title: const Text('Memory history')),
      body: versions == null && _error == null
          ? const Center(child: CircularProgressIndicator())
          : RefreshIndicator(
              onRefresh: _load,
              child: ContentWidth(
                child: ListView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  padding: const EdgeInsets.only(bottom: 32),
                  children: [
                    if (_error != null)
                      Padding(
                        padding: const EdgeInsets.all(16),
                        child: NoticeBox(tone: NoticeTone.error, title: 'Could not read the history', text: _error!),
                      )
                    else if (versions!.isEmpty)
                      const Padding(
                        padding: EdgeInsets.all(16),
                        child: NoticeBox(
                          tone: NoticeTone.info,
                          title: 'No versions yet',
                          text: 'Each time a computer syncs the memory, a version is saved here.',
                        ),
                      )
                    else
                      for (final (day, group) in _byDay(context, versions)) ...[
                        SectionHeader(day),
                        for (final v in group)
                          _VersionTile(version: v, here: widget.machineName, onTap: () => _open(v)),
                      ],
                  ],
                ),
              ),
            ),
    );
  }

  static List<(String, List<MemoryVersion>)> _byDay(BuildContext context, List<MemoryVersion> versions) {
    final groups = <(String, List<MemoryVersion>)>[];
    for (final v in versions) {
      final day = MemoryDates.day(context, v.time);
      if (groups.isEmpty || groups.last.$1 != day) groups.add((day, []));
      groups.last.$2.add(v);
    }
    return groups;
  }
}

/// Dates as the history screens show them.
abstract final class MemoryDates {
  /// "Today", "Yesterday" or the date.
  static String day(BuildContext context, DateTime? t, {DateTime? now}) {
    if (t == null) return 'Unknown date';
    final today = DateUtils.dateOnly(now ?? DateTime.now());
    final date = DateUtils.dateOnly(t);
    if (date == today) return 'Today';
    if (date == today.subtract(const Duration(days: 1))) return 'Yesterday';
    return MaterialLocalizations.of(context).formatMediumDate(date);
  }

  static String time(BuildContext context, DateTime t) => MaterialLocalizations.of(context)
      .formatTimeOfDay(TimeOfDay.fromDateTime(t), alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context));

  /// "Tuesday, December 8, 2026 at 14:32".
  static String full(BuildContext context, DateTime? t) =>
      t == null ? 'Unknown date' : '${MaterialLocalizations.of(context).formatFullDate(t)} at ${time(context, t)}';
}

class _VersionTile extends StatelessWidget {
  const _VersionTile({required this.version, required this.here, required this.onTap});

  final MemoryVersion version;
  final String here;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = AppColorsTheme.of(context);
    final time = version.time;
    final elsewhere = version.machine.isNotEmpty && version.machine != here;
    return ListTile(
      leading: Icon(elsewhere ? Icons.devices_other : Icons.computer, color: colors.accent),
      title: Text(version.machine.isEmpty ? 'Unknown computer' : version.machine),
      subtitle: Text(version.summary, maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: time == null
          ? null
          : Text(MemoryDates.time(context, time), style: TextStyle(color: colors.muted, fontSize: 13)),
      onTap: onTap,
    );
  }
}

/// Asks before bringing back a version: a dialog that says what happens,
/// then the fingerprint. True when both said yes.
Future<bool> _confirmRestore(BuildContext context, DeviceUnlock unlock, MemoryVersion version, String? path) async {
  final what = path == null ? 'All of the memory goes' : '${MemoryPaths.displayName(path)} goes';
  final from = [if (version.machine.isNotEmpty) version.machine, MemoryDates.full(context, version.time)].join(', ');
  final sure = await Confirm.ask(
    context,
    title: path == null ? 'Restore all memory?' : 'Restore this file?',
    message:
        '$what back to how it was in version ${version.short} ($from).\n\n'
        'This is saved as a new version on top, so nothing is lost and you can undo it from the history. '
        'It syncs to every computer.',
    action: 'Restore',
    destructive: false,
  );
  if (!sure) return false;
  try {
    return await unlock.confirmTo('Restore memory');
  } catch (_) {
    return false;
  }
}

/// Runs a restore after asking; says how it went. True when it was done.
Future<bool> _restore(
  BuildContext context, {
  required CompanionAgent agent,
  required DeviceUnlock unlock,
  required MemoryVersion version,
  required void Function(String? busy, String? error) report,
  String? path,
}) async {
  if (!await _confirmRestore(context, unlock, version, path)) return false;
  report('Restoring…', null);
  try {
    final result = await agent.restore(version.rev, path: path);
    final short = result.restored.isNotEmpty ? result.restored : version.short;
    if (context.mounted) {
      Toast.show(context, 'Restored to $short — ${SettingsFormat.count(result.files, 'file', 'files')}');
    }
    report(null, null);
    return true;
  } catch (e) {
    report(null, 'Could not restore: $e');
    return false;
  }
}

/// One version: where and when it was made, and the files it changed.
class MemoryVersionScreen extends StatefulWidget {
  const MemoryVersionScreen({
    super.key,
    required this.agent,
    required this.version,
    this.latest = false,
    this.unlock = const DeviceUnlock(),
  });

  final CompanionAgent agent;
  final MemoryVersion version;

  /// This is the memory as it is now, so there is nothing to bring back.
  final bool latest;
  final DeviceUnlock unlock;

  @override
  State<MemoryVersionScreen> createState() => _MemoryVersionScreenState();
}

class _MemoryVersionScreenState extends State<MemoryVersionScreen> {
  String? _busy;
  String? _error;

  MemoryVersion get _version => widget.version;

  void _report(String? busy, String? error) {
    if (mounted) {
      setState(() {
        _busy = busy;
        _error = error;
      });
    }
  }

  Future<void> _restoreAll() async {
    final done = await _restore(
      context,
      agent: widget.agent,
      unlock: widget.unlock,
      version: _version,
      report: _report,
    );
    if (done && mounted) Navigator.of(context).pop(true);
  }

  Future<void> _openFile(ChangedFile file) async {
    final restored = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => MemoryFileScreen(
          agent: widget.agent,
          version: _version,
          file: file,
          latest: widget.latest,
          unlock: widget.unlock,
        ),
      ),
    );
    if (restored == true && mounted) Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppColorsTheme.of(context);
    final text = Theme.of(context).textTheme;
    return Scaffold(
      appBar: AppBar(title: Text('Version ${_version.short}')),
      body: ContentWidth(
        child: ListView(
          padding: const EdgeInsets.only(bottom: 32),
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _version.machine.isEmpty ? 'Unknown computer' : 'From ${_version.machine}',
                    style: text.titleMedium,
                  ),
                  const SizedBox(height: 4),
                  Text(MemoryDates.full(context, _version.time), style: text.bodyMedium?.copyWith(color: colors.muted)),
                  const SizedBox(height: 4),
                  MonoText(_version.short, style: TextStyle(color: colors.muted, fontSize: 12)),
                ],
              ),
            ),
            SectionHeader(SettingsFormat.count(_version.files.length, 'changed file', 'changed files')),
            for (final f in _version.files)
              ListTile(
                leading: ChangeBadge(f.change),
                title: Text(MemoryPaths.displayName(f.path), maxLines: 2, overflow: TextOverflow.ellipsis),
                subtitle: MonoText(f.path, style: TextStyle(color: colors.muted, fontSize: 12), maxLines: 1),
                trailing: const Icon(Icons.chevron_right),
                onTap: _busy != null ? null : () => _openFile(f),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
              child: _RestorePanel(
                latest: widget.latest,
                label: 'Restore all memory to this version',
                busy: _busy,
                error: _error,
                onRestore: _restoreAll,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The restore button with its explanation, progress and error.
class _RestorePanel extends StatelessWidget {
  const _RestorePanel({
    required this.latest,
    required this.label,
    required this.busy,
    required this.error,
    required this.onRestore,
  });

  final bool latest;
  final String label;
  final String? busy;
  final String? error;
  final VoidCallback onRestore;

  @override
  Widget build(BuildContext context) {
    if (latest) {
      return const NoticeBox(tone: NoticeTone.info, text: 'This is the memory as it is now.');
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (error != null) ...[NoticeBox(tone: NoticeTone.error, text: error!), const SizedBox(height: 12)],
        if (busy != null) ...[BusyNote(busy!), const SizedBox(height: 12)],
        FilledButton.tonalIcon(
          onPressed: busy != null ? null : onRestore,
          icon: const Icon(Icons.restore),
          label: Text(label),
        ),
        const SizedBox(height: 8),
        const HelpText('Saved as a new version on top, so nothing is lost. It syncs to every computer.'),
      ],
    );
  }
}

/// A letter in a small coloured box: A added, M changed, D removed.
class ChangeBadge extends StatelessWidget {
  const ChangeBadge(this.change, {super.key});

  final FileChange change;

  @override
  Widget build(BuildContext context) {
    final colors = AppColorsTheme.of(context);
    final tint = switch (change) {
      FileChange.added => colors.live,
      FileChange.modified => colors.accent,
      FileChange.deleted => colors.danger,
    };
    return Semantics(
      label: switch (change) {
        FileChange.added => 'Added',
        FileChange.modified => 'Changed',
        FileChange.deleted => 'Removed',
      },
      excludeSemantics: true,
      child: Container(
        width: 28,
        height: 28,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: tint.withValues(alpha: 0.15),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: tint.withValues(alpha: 0.5)),
        ),
        child: Text(
          change.letter,
          style: TextStyle(color: tint, fontWeight: FontWeight.w600),
        ),
      ),
    );
  }
}

/// One file in one version: what changed, or the whole text then.
class MemoryFileScreen extends StatefulWidget {
  const MemoryFileScreen({
    super.key,
    required this.agent,
    required this.version,
    required this.file,
    this.latest = false,
    this.unlock = const DeviceUnlock(),
  });

  final CompanionAgent agent;
  final MemoryVersion version;
  final ChangedFile file;
  final bool latest;
  final DeviceUnlock unlock;

  @override
  State<MemoryFileScreen> createState() => _MemoryFileScreenState();
}

class _MemoryFileScreenState extends State<MemoryFileScreen> {
  late Future<MemoryFileVersion> _file = _fetch();
  bool _fullText = false;
  String? _busy;
  String? _error;

  Future<MemoryFileVersion> _fetch() async {
    final file = await widget.agent.show(widget.version.rev, widget.file.path);
    // Nothing to compare with (a new file, say): show the text.
    if (file.diff.trim().isEmpty) _fullText = file.exists;
    return file;
  }

  Future<void> _restoreFile() async {
    final done = await _restore(
      context,
      agent: widget.agent,
      unlock: widget.unlock,
      version: widget.version,
      path: widget.file.path,
      report: (busy, error) {
        if (mounted) {
          setState(() {
            _busy = busy;
            _error = error;
          });
        }
      },
    );
    if (done && mounted) Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppColorsTheme.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(MemoryPaths.displayName(widget.file.path))),
      body: FutureBuilder(
        future: _file,
        builder: (context, snap) {
          if (snap.connectionState != ConnectionState.done) return const Center(child: CircularProgressIndicator());
          if (snap.hasError) {
            return EmptyState(
              icon: Icons.cloud_off,
              title: 'Could not read this file',
              message: '${snap.error}',
              actionLabel: 'Try again',
              onAction: () => setState(() => _file = _fetch()),
            );
          }
          final file = snap.data!;
          return ContentWidth(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
              children: [
                MonoText(
                  '${widget.file.path} · ${widget.version.short}',
                  style: TextStyle(color: colors.muted, fontSize: 12),
                  maxLines: 2,
                ),
                const SizedBox(height: 12),
                SegmentedButton<bool>(
                  segments: const [
                    ButtonSegment(value: false, label: Text('Changes'), icon: Icon(Icons.difference_outlined)),
                    ButtonSegment(value: true, label: Text('Full text'), icon: Icon(Icons.article_outlined)),
                  ],
                  selected: {_fullText},
                  onSelectionChanged: (s) => setState(() => _fullText = s.first),
                ),
                const SizedBox(height: 12),
                if (_fullText) _FullText(file) else DiffView(file.diff),
                const SizedBox(height: 16),
                _RestorePanel(
                  latest: widget.latest,
                  label: 'Restore this file',
                  busy: _busy,
                  error: _error,
                  onRestore: _restoreFile,
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _FullText extends StatelessWidget {
  const _FullText(this.file);

  final MemoryFileVersion file;

  @override
  Widget build(BuildContext context) {
    final colors = AppColorsTheme.of(context);
    if (!file.exists) {
      return const NoticeBox(tone: NoticeTone.info, text: 'This version removed the file.');
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (file.truncated) ...[
          const NoticeBox(tone: NoticeTone.info, text: 'The file is long; only its start is shown.'),
          const SizedBox(height: 8),
        ],
        _CodeBox(
          child: MonoText(
            file.text.isEmpty ? '(empty)' : file.text,
            style: TextStyle(color: colors.text, fontSize: 12, height: 1.4),
            selectable: true,
          ),
        ),
      ],
    );
  }
}

/// A unified diff: added lines green, removed lines red, the rest plain.
class DiffView extends StatelessWidget {
  const DiffView(this.diff, {super.key});

  final String diff;

  /// The lines worth showing; git's file headers are left out.
  static List<String> lines(String diff) => [
    for (final line in diff.split('\n'))
      if (!line.startsWith('diff --git') &&
          !line.startsWith('index ') &&
          !line.startsWith('--- ') &&
          !line.startsWith('+++ ') &&
          !line.startsWith('new file mode') &&
          !line.startsWith('deleted file mode') &&
          !line.startsWith(r'\ No newline'))
        line,
  ];

  @override
  Widget build(BuildContext context) {
    final colors = AppColorsTheme.of(context);
    final shown = lines(diff.trimRight());
    if (diff.trim().isEmpty || shown.isEmpty) {
      return const NoticeBox(tone: NoticeTone.info, text: 'No changes to show for this file.');
    }
    return _CodeBox(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [for (final line in shown) _DiffLine(line, colors)],
      ),
    );
  }
}

class _DiffLine extends StatelessWidget {
  const _DiffLine(this.line, this.colors);

  final String line;
  final AppColors colors;

  @override
  Widget build(BuildContext context) {
    final (Color? tint, Color fg) = switch (line) {
      _ when line.startsWith('+') => (colors.live, colors.text),
      _ when line.startsWith('-') => (colors.danger, colors.text),
      _ when line.startsWith('@@') => (null, colors.accent),
      _ => (null, colors.muted),
    };
    return Container(
      color: tint?.withValues(alpha: 0.16),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 1),
      child: MonoText(line.isEmpty ? ' ' : line, style: TextStyle(color: fg, fontSize: 12, height: 1.4)),
    );
  }
}

class _CodeBox extends StatelessWidget {
  const _CodeBox({required this.child, this.padding = const EdgeInsets.all(12)});

  final Widget child;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    final colors = AppColorsTheme.of(context);
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: colors.outline),
      ),
      clipBehavior: Clip.antiAlias,
      child: child,
    );
  }
}
