import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:multiplex/app/app_scope.dart';
import 'package:multiplex/app/theme.dart';
import 'package:multiplex/companion/companion_agent.dart';
import 'package:multiplex/companion/memory_history.dart';
import 'package:multiplex/data/models.dart';
import 'package:multiplex/data/vault_backend.dart';
import 'package:multiplex/data/vault_store.dart';
import 'package:multiplex/sessions/session_manager.dart';
import 'package:multiplex/src/rust/api/ssh_types.dart';
import 'package:multiplex/ui/companion/companion_screen.dart';
import 'package:multiplex/ui/companion/memory_history_screen.dart';

import 'security/fakes.dart';

ExecOutput _out(Object json) => ExecOutput(stdout: jsonEncode(json), stderr: '', exitCode: 0, truncated: false);

int _epoch(DateTime t) => t.millisecondsSinceEpoch ~/ 1000;

const _memory = 'claude/projects/~-Work-app/memory/MEMORY.md';

/// A computer whose hub holds three versions over three days.
class _Hub {
  final log = <String>[];
  Object restoreReply = {'ok': true, 'rev': 'f' * 40, 'restored': 'bbb2222', 'files': 1};

  static List<Map<String, dynamic>> versions() {
    final today = DateUtils.dateOnly(DateTime.now());
    return [
      {
        'rev': 'a' * 40,
        'short': 'aaa1111',
        'time': _epoch(today.add(const Duration(minutes: 5))),
        'machine': 'omarchy',
        'message': 'Memory from omarchy',
        'files': [
          {'path': 'claude/CLAUDE.md', 'change': 'M'},
          {'path': _memory, 'change': 'A'},
          {'path': 'sessions/s1.json', 'change': 'M'},
        ],
      },
      {
        'rev': 'b' * 40,
        'short': 'bbb2222',
        'time': _epoch(today.subtract(const Duration(hours: 6))),
        'machine': 'laptop',
        'message': 'Memory from laptop',
        'files': [
          {'path': _memory, 'change': 'M'},
        ],
      },
      {
        'rev': 'c' * 40,
        'short': 'ccc3333',
        'time': _epoch(today.subtract(const Duration(days: 3))),
        'machine': 'classa',
        'message': 'Memory from classa',
        'files': [
          {'path': 'claude/CLAUDE.md', 'change': 'D'},
        ],
      },
    ];
  }

  Future<ExecOutput> run(String c) async {
    log.add(c);
    if (c.contains(' history ')) return _out({'ok': true, 'versions': versions()});
    if (c.contains(' show ')) {
      return _out({
        'ok': true,
        'rev': 'b' * 40,
        'path': _memory,
        'text': '# Project\n- uses Postgres\n',
        'exists': true,
        'truncated': false,
        'diff': 'diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1,2 +1,2 @@\n # Project\n-- uses SQLite\n+- uses Postgres\n',
      });
    }
    if (c.contains(' restore ')) return _out(restoreReply);
    return _out({'ok': true});
  }

  List<String> get restores => [
    for (final c in log)
      if (c.contains(' restore ')) c.substring(c.indexOf('restore ')),
  ];

  int get historyCalls => log.where((c) => c.contains(' history ')).length;
}

void main() {
  late VaultStore store;
  late SessionManager sessions;

  setUp(() async {
    store = await VaultStore.open(MemoryBackend());
    sessions = SessionManager(store);
  });

  Future<void> show(WidgetTester tester, Widget home) async {
    tester.view.physicalSize = const Size(420, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      AppScope(
        vault: store,
        manager: sessions,
        child: MaterialApp(theme: AppTheme.build(store.activeTheme), home: home),
      ),
    );
    await tester.pumpAndSettle();
  }

  group('Models', () {
    test('a version parses, with a one-line summary', () {
      final v = MemoryVersion.fromJson(_Hub.versions().first);
      expect(v.rev, 'a' * 40);
      expect(v.short, 'aaa1111');
      expect(v.machine, 'omarchy');
      expect(v.time, isNotNull);
      expect(v.files.map((f) => f.change), [FileChange.modified, FileChange.added, FileChange.modified]);
      expect(v.summary, 'CLAUDE.md and 2 more');
      expect(MemoryVersion.fromJson(_Hub.versions()[1]).summary, 'MEMORY.md');
      expect(
        MemoryVersion.fromJson({
          'rev': '1234567890',
          'files': [
            {'path': 'claude/CLAUDE.md', 'change': 'M'},
            {'path': 'sessions/x.json', 'change': 'A'},
          ],
        }).summary,
        'CLAUDE.md and a session record',
      );
      final bare = MemoryVersion.fromJson({'rev': '1234567890abc'});
      expect(bare.short, '1234567');
      expect(bare.time, isNull);
      expect(bare.files, isEmpty);
    });

    test('a file version and a restore result parse', () {
      final f = MemoryFileVersion.fromJson({
        'rev': 'r',
        'path': 'p',
        'text': 't',
        'exists': false,
        'truncated': true,
        'diff': 'd',
      });
      expect([f.rev, f.path, f.text, f.diff], ['r', 'p', 't', 'd']);
      expect(f.exists, isFalse);
      expect(f.truncated, isTrue);
      final r = RestoreResult.fromJson({'ok': true, 'rev': 'new', 'restored': 'abc1234', 'files': 3});
      expect([r.rev, r.restored, r.files], ['new', 'abc1234', 3]);
    });

    test('hub paths get friendly names', () {
      expect(MemoryPaths.displayName('claude/CLAUDE.md'), 'Global memory (CLAUDE.md)');
      expect(MemoryPaths.displayName(_memory), '~/Work/app · MEMORY.md');
      expect(MemoryPaths.displayName('claude/projects/-srv-site/memory/notes.md'), '/srv/site · notes.md');
      expect(MemoryPaths.displayName('sessions/abc.json'), 'Session record');
      expect(MemoryPaths.displayName('claude/agents/reviewer.md'), 'agents/reviewer.md');
      expect(MemoryPaths.displayName('other/file'), 'other/file');
    });

    test('the agent is asked with every argument quoted', () async {
      final hub = _Hub();
      final agent = CompanionAgent(hub.run);
      await agent.history(limit: 10, path: "it's.md");
      await agent.show('abc', 'claude/CLAUDE.md');
      await agent.restore('abc');
      expect(hub.log, [
        "${CompanionAgent.program} history --limit 10 --path 'it'\\''s.md'",
        "${CompanionAgent.program} show 'abc' 'claude/CLAUDE.md'",
        "${CompanionAgent.program} restore 'abc'",
      ]);
    });
  });

  group('Memory history screen', () {
    testWidgets('lists versions grouped by day', (tester) async {
      final hub = _Hub();
      await show(tester, MemoryHistoryScreen(agent: CompanionAgent(hub.run), machineName: 'omarchy'));
      expect(hub.log.single, contains('history --limit 50'));
      expect(find.text('Today'), findsOneWidget);
      expect(find.text('Yesterday'), findsOneWidget);
      expect(find.text('omarchy'), findsOneWidget);
      expect(find.text('laptop'), findsOneWidget);
      expect(find.text('classa'), findsOneWidget);
      expect(find.text('CLAUDE.md and 2 more'), findsOneWidget);
      // The third is under its date.
      final y = tester.getTopLeft(find.text('Yesterday')).dy;
      expect(tester.getTopLeft(find.text('laptop')).dy, greaterThan(y));
      expect(tester.getTopLeft(find.text('classa')).dy, greaterThan(tester.getTopLeft(find.text('laptop')).dy));
    });

    testWidgets('shows when there is nothing yet, and the agent\'s error', (tester) async {
      await show(
        tester,
        MemoryHistoryScreen(
          agent: CompanionAgent((_) async => _out({'ok': true, 'versions': <Object>[]})),
          machineName: 'omarchy',
        ),
      );
      expect(find.text('No versions yet'), findsOneWidget);

      await show(
        tester,
        MemoryHistoryScreen(
          key: UniqueKey(),
          agent: CompanionAgent((_) async => _out({'ok': false, 'error': 'Memory sync is off'})),
          machineName: 'omarchy',
        ),
      );
      expect(find.text('Memory sync is off'), findsOneWidget);
    });

    testWidgets('a version lists its files; a file shows its changes and full text', (tester) async {
      final hub = _Hub();
      await show(tester, MemoryHistoryScreen(agent: CompanionAgent(hub.run), machineName: 'omarchy'));
      await tester.tap(find.text('omarchy'));
      await tester.pumpAndSettle();
      expect(find.text('Version aaa1111'), findsOneWidget);
      expect(find.text('Global memory (CLAUDE.md)'), findsOneWidget);
      expect(find.text('~/Work/app · MEMORY.md'), findsOneWidget);
      expect(find.text('Session record'), findsOneWidget);
      expect(find.text('A'), findsOneWidget);
      expect(find.text('M'), findsNWidgets(2));
      // The newest version is the memory as it is.
      expect(find.text('Restore all memory to this version'), findsNothing);

      await tester.tap(find.text('~/Work/app · MEMORY.md'));
      await tester.pumpAndSettle();
      expect(hub.log.last, endsWith("show '${'a' * 40}' '$_memory'"));
      expect(find.text('+- uses Postgres'), findsOneWidget);
      expect(find.text('-- uses SQLite'), findsOneWidget);
      expect(find.text('+++ b/x'), findsNothing);
      final added = tester.widget<Container>(
        find.ancestor(of: find.text('+- uses Postgres'), matching: find.byType(Container)).first,
      );
      final colors = AppColorsTheme.of(tester.element(find.text('+- uses Postgres')));
      expect(added.color, colors.live.withValues(alpha: 0.16));

      await tester.tap(find.text('Full text'));
      await tester.pumpAndSettle();
      expect(find.text('# Project\n- uses Postgres\n'), findsOneWidget);
    });

    testWidgets('restoring a file asks, needs the fingerprint, then sends it and goes back', (tester) async {
      final hub = _Hub();
      final unlock = FakeUnlock();
      await show(tester, MemoryHistoryScreen(agent: CompanionAgent(hub.run), machineName: 'omarchy', unlock: unlock));
      await tester.tap(find.text('laptop'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('~/Work/app · MEMORY.md'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Restore this file'));
      await tester.pumpAndSettle();
      expect(find.text('Restore this file?'), findsOneWidget);
      final dialog = find.byType(AlertDialog);
      expect(find.descendant(of: dialog, matching: find.textContaining('new version on top')), findsOneWidget);
      expect(find.descendant(of: dialog, matching: find.textContaining('every computer')), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, 'Restore'));
      await tester.pumpAndSettle();
      expect(unlock.reasons, ['Restore memory']);
      expect(hub.restores, ["restore '${'b' * 40}' --path '$_memory'"]);
      expect(find.text('Memory history'), findsOneWidget);
      expect(find.text('Restored to bbb2222 — 1 file'), findsOneWidget);
      expect(hub.historyCalls, 2);
    });

    testWidgets('restoring all memory sends no path', (tester) async {
      final hub = _Hub()..restoreReply = {'ok': true, 'rev': 'new', 'restored': 'ccc3333', 'files': 3};
      await show(
        tester,
        MemoryHistoryScreen(agent: CompanionAgent(hub.run), machineName: 'omarchy', unlock: FakeUnlock()),
      );
      await tester.tap(find.text('classa'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Restore all memory to this version'));
      await tester.pumpAndSettle();
      expect(find.text('Restore all memory?'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, 'Restore'));
      await tester.pumpAndSettle();
      expect(hub.restores, ["restore '${'c' * 40}'"]);
      expect(find.text('Restored to ccc3333 — 3 files'), findsOneWidget);
    });

    testWidgets('a cancelled dialog or fingerprint sends nothing', (tester) async {
      final hub = _Hub();
      final unlock = FakeUnlock(FakeUnlock.cancelled);
      await show(tester, MemoryHistoryScreen(agent: CompanionAgent(hub.run), machineName: 'omarchy', unlock: unlock));
      await tester.tap(find.text('laptop'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Restore all memory to this version'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(unlock.reasons, isEmpty);

      await tester.tap(find.text('Restore all memory to this version'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Restore'));
      await tester.pumpAndSettle();
      expect(unlock.reasons, ['Restore memory']);
      expect(hub.restores, isEmpty);
      expect(find.text('Version bbb2222'), findsOneWidget);
    });

    testWidgets('the agent\'s refusal is shown and the screen stays', (tester) async {
      final hub = _Hub()..restoreReply = {'ok': false, 'error': 'Memory sync is off on this computer'};
      await show(
        tester,
        MemoryHistoryScreen(agent: CompanionAgent(hub.run), machineName: 'omarchy', unlock: FakeUnlock()),
      );
      await tester.tap(find.text('laptop'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Restore all memory to this version'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Restore'));
      await tester.pumpAndSettle();
      expect(hub.restores, hasLength(1));
      expect(find.text('Could not restore: Memory sync is off on this computer'), findsOneWidget);
      expect(find.text('Version bbb2222'), findsOneWidget);
      expect(hub.historyCalls, 1);
    });
  });

  group('Companion panel', () {
    const host = Host(id: 'h1', label: 'omarchy', address: '10.0.0.2');

    Future<ExecOutput> computer(String c) async => _out(
      c.contains(' status')
          ? {'ok': true, 'version': '1', 'machine': 'omarchy', 'hooks': true, 'claude': true, 'omarchy': false}
          : c.contains(' history ')
          ? {'ok': true, 'versions': _Hub.versions()}
          : {'ok': true},
    );

    Widget panel() => Scaffold(
      body: CompanionPanel(
        host: host,
        agent: CompanionAgent(computer),
        enroll: () async => {'ok': true},
        remove: () async {},
        continueWork: (_) {},
      ),
    );

    testWidgets('offers memory history only once the computer is a companion', (tester) async {
      await show(tester, panel());
      expect(find.text('Memory history'), findsNothing);

      store.updateCompanion(store.companion.withMachine('h1'));
      await show(tester, panel());
      expect(find.text('See and restore earlier versions'), findsOneWidget);
      await tester.tap(find.text('Memory history'));
      await tester.pumpAndSettle();
      expect(find.byType(MemoryHistoryScreen), findsOneWidget);
      expect(find.text('laptop'), findsOneWidget);
    });
  });
}
