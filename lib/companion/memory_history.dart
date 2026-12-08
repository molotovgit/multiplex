/// Earlier versions of the AI memory, as the hub keeps them: every sync
/// from a computer is one version, and any of them can be brought back.
library;

/// How a file changed in a version.
enum FileChange {
  added('A'),
  modified('M'),
  deleted('D');

  const FileChange(this.letter);

  final String letter;

  static FileChange parse(Object? letter) => switch (letter) {
    'A' => added,
    'D' => deleted,
    _ => modified,
  };
}

/// One file a version touched, by its path in the hub.
class ChangedFile {
  const ChangedFile({required this.path, required this.change});

  final String path;
  final FileChange change;

  factory ChangedFile.fromJson(Map<String, dynamic> j) =>
      ChangedFile(path: j['path'] as String? ?? '', change: FileChange.parse(j['change']));
}

/// One saved state of the memory: who made it, when, and what changed.
class MemoryVersion {
  const MemoryVersion({
    required this.rev,
    required this.short,
    required this.time,
    required this.machine,
    required this.message,
    required this.files,
  });

  final String rev;
  final String short;
  final DateTime? time;

  /// The computer it came from.
  final String machine;
  final String message;
  final List<ChangedFile> files;

  factory MemoryVersion.fromJson(Map<String, dynamic> j) {
    final rev = j['rev'] as String? ?? '';
    final short = j['short'] as String? ?? '';
    return MemoryVersion(
      rev: rev,
      short: short.isNotEmpty ? short : (rev.length > 7 ? rev.substring(0, 7) : rev),
      time: _time(j['time']),
      machine: j['machine'] as String? ?? '',
      message: j['message'] as String? ?? '',
      files: [
        for (final f in (j['files'] as List? ?? const []))
          if (f is Map) ChangedFile.fromJson(f.cast<String, dynamic>()),
      ],
    );
  }

  /// "CLAUDE.md", "CLAUDE.md and MEMORY.md", "CLAUDE.md and 2 more".
  String get summary {
    if (files.isEmpty) return message.isNotEmpty ? message : 'No file changes';
    final first = MemoryPaths.shortName(files.first.path);
    return switch (files.length) {
      1 => first,
      2 => '$first and ${MemoryPaths.shortName(files[1].path)}',
      _ => '$first and ${files.length - 1} more',
    };
  }
}

/// A file as it was in one version, with what that version changed in it.
class MemoryFileVersion {
  const MemoryFileVersion({
    required this.rev,
    required this.path,
    required this.text,
    required this.exists,
    required this.truncated,
    required this.diff,
  });

  final String rev;
  final String path;
  final String text;

  /// False when the version removed the file.
  final bool exists;

  /// Only the start of [text] came over.
  final bool truncated;

  /// A unified diff against the version before; empty when there is none.
  final String diff;

  factory MemoryFileVersion.fromJson(Map<String, dynamic> j) => MemoryFileVersion(
    rev: j['rev'] as String? ?? '',
    path: j['path'] as String? ?? '',
    text: j['text'] as String? ?? '',
    exists: j['exists'] != false,
    truncated: j['truncated'] == true,
    diff: j['diff'] as String? ?? '',
  );
}

/// What bringing back a version did: [rev] is the new version on top.
class RestoreResult {
  const RestoreResult({required this.rev, required this.restored, required this.files});

  final String rev;

  /// The short id of the version that was brought back.
  final String restored;
  final int files;

  factory RestoreResult.fromJson(Map<String, dynamic> j) => RestoreResult(
    rev: j['rev'] as String? ?? '',
    restored: j['restored'] as String? ?? '',
    files: (j['files'] as num?)?.toInt() ?? 0,
  );
}

/// Friendly names for paths in the hub.
abstract final class MemoryPaths {
  static const _projects = 'claude/projects/';

  /// "Global memory (CLAUDE.md)", "~/Work/app · MEMORY.md", "Session record".
  static String displayName(String path) {
    if (path == 'claude/CLAUDE.md') return 'Global memory (CLAUDE.md)';
    if (path.startsWith('sessions/')) return 'Session record';
    if (path.startsWith(_projects)) {
      final rest = path.substring(_projects.length);
      final slash = rest.indexOf('/');
      if (slash > 0) {
        var file = rest.substring(slash + 1);
        if (file.startsWith('memory/')) file = file.substring('memory/'.length);
        return '${projectFolder(rest.substring(0, slash))} · $file';
      }
    }
    if (path.startsWith('claude/')) return path.substring('claude/'.length);
    return path;
  }

  /// The file's own name, for one-line summaries.
  static String shortName(String path) {
    if (path.startsWith('sessions/')) return 'a session record';
    final slash = path.lastIndexOf('/');
    return slash < 0 ? path : path.substring(slash + 1);
  }

  /// Claude names a project's folder after its path with each "/" written
  /// "-", so "~-Work-app" is "~/Work/app". A "-" in a real folder name
  /// cannot be told apart, so this is a best guess.
  static String projectFolder(String encoded) {
    if (encoded.startsWith('~-')) return '~/${encoded.substring(2).replaceAll('-', '/')}';
    if (encoded.startsWith('-')) return encoded.replaceAll('-', '/');
    return encoded;
  }
}

DateTime? _time(Object? seconds) =>
    seconds is num && seconds > 0 ? DateTime.fromMillisecondsSinceEpoch(seconds.toInt() * 1000) : null;
