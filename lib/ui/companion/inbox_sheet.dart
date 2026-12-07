import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/app_scope.dart';
import '../../app/lock_gate.dart';
import '../../app/theme.dart';
import '../../companion/companion_requests.dart';
import '../../companion/companion_scope.dart';
import '../../companion/companion_service.dart';
import '../common/widgets.dart';

/// Claude's open questions, permission prompts and root requests from every
/// companion computer, answered from the phone.
class InboxSheet extends StatefulWidget {
  const InboxSheet({super.key, this.unlock = const DeviceUnlock()});

  final DeviceUnlock unlock;

  /// How many inbox sheets are on screen, so the pill can step aside.
  static final showing = ValueNotifier<int>(0);

  /// Opens the sheet; with app lock on, only after the owner unlocks.
  static Future<void> open(BuildContext context, {DeviceUnlock unlock = const DeviceUnlock()}) async {
    if (AppScope.store(context).settings.appLock && !await _confirm(unlock, 'Answer Claude')) return;
    if (!context.mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => InboxSheet(unlock: unlock),
    );
  }

  static Future<bool> _confirm(DeviceUnlock unlock, String reason) async {
    try {
      return await unlock.confirmTo(reason);
    } catch (_) {
      return false;
    }
  }

  @override
  State<InboxSheet> createState() => _InboxSheetState();
}

class _InboxSheetState extends State<InboxSheet> {
  @override
  void initState() {
    super.initState();
    // Not during this build: the pill listens and redraws.
    scheduleMicrotask(() => InboxSheet.showing.value++);
  }

  @override
  void dispose() {
    scheduleMicrotask(() => InboxSheet.showing.value--);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final companion = CompanionScope.maybeOf(context);
    final pending = companion?.pending ?? const <CompanionRequest>[];
    final text = Theme.of(context).textTheme;
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.75,
      maxChildSize: 0.95,
      builder: (context, scroll) => ListView(
        controller: scroll,
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        children: [
          Text('Claude needs you', style: text.titleLarge),
          const SizedBox(height: 12),
          if (pending.isEmpty)
            const EmptyState(icon: Icons.task_alt, title: 'All answered', message: 'Nothing is waiting for you.')
          else
            for (final request in pending)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: RequestCard(
                  key: ValueKey(request.id),
                  request: request,
                  companion: companion!,
                  unlock: widget.unlock,
                ),
              ),
        ],
      ),
    );
  }
}

/// One request, with the controls to answer it.
class RequestCard extends StatefulWidget {
  const RequestCard({super.key, required this.request, required this.companion, required this.unlock});

  final CompanionRequest request;
  final CompanionService companion;
  final DeviceUnlock unlock;

  @override
  State<RequestCard> createState() => _RequestCardState();
}

class _RequestCardState extends State<RequestCard> {
  /// Picked labels per question.
  final _picked = <String, Set<String>>{};
  final _typed = <String, TextEditingController>{};
  final _reason = TextEditingController();
  bool _sending = false;

  CompanionRequest get _request => widget.request;

  @override
  void dispose() {
    for (final c in _typed.values) {
      c.dispose();
    }
    _reason.dispose();
    super.dispose();
  }

  TextEditingController _other(String question) =>
      _typed.putIfAbsent(question, () => TextEditingController()..addListener(() => setState(() {})));

  /// The answer to each question: typed text wins over picked options.
  Map<String, String> get _answers => {
    for (final q in _request.questions)
      if (_other(q.question).text.trim().isNotEmpty)
        q.question: _other(q.question).text.trim()
      else if ((_picked[q.question] ?? const {}).isNotEmpty)
        q.question: q.options.map((o) => o.label).where(_picked[q.question]!.contains).join(', '),
  };

  Future<void> _send(Map<String, dynamic> answer, {String? confirm}) async {
    if (confirm != null && !await InboxSheet._confirm(widget.unlock, confirm)) return;
    setState(() => _sending = true);
    try {
      await widget.companion.answer(_request, answer);
    } catch (e) {
      if (mounted) {
        setState(() => _sending = false);
        Toast.show(context, 'Could not answer: $e');
      }
    }
  }

  Future<void> _approveRoot() async {
    var password = widget.companion.rootPassword(_request.hostId);
    var remember = false;
    if (password == null) {
      final asked = await _RootPasswordDialog.ask(context, _request.machine);
      if (asked == null) return;
      (password, remember) = asked;
    }
    if (!await InboxSheet._confirm(widget.unlock, 'Run as root on ${_request.machine}')) return;
    if (remember) widget.companion.saveRootPassword(_request.hostId, password);
    await _send(CompanionRequest.password(password));
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppColorsTheme.of(context);
    final text = Theme.of(context).textTheme;
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(
                  switch (_request.kind) {
                    RequestKind.question => Icons.help_outline,
                    RequestKind.permission => Icons.verified_user_outlined,
                    RequestKind.sudo => Icons.admin_panel_settings_outlined,
                  },
                  color: colors.accent,
                  size: 20,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _request.cwd.isEmpty ? _request.machine : '${_request.machine} · ${_request.cwd}',
                    style: text.labelMedium?.copyWith(color: colors.muted),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            ...switch (_request.kind) {
              RequestKind.question => _question(text, colors),
              RequestKind.permission => _permission(text, colors),
              RequestKind.sudo => _sudo(text, colors),
            },
            if (_sending) const Padding(padding: EdgeInsets.only(top: 12), child: LinearProgressIndicator()),
          ],
        ),
      ),
    );
  }

  Widget _code(String code, AppColors colors) => Container(
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(color: colors.raised, borderRadius: BorderRadius.circular(10)),
    child: MonoText(code, selectable: true, maxLines: 8),
  );

  List<Widget> _question(TextTheme text, AppColors colors) {
    final complete = _answers.length == _request.questions.length;
    return [
      for (final q in _request.questions) ...[
        if (q.header.isNotEmpty) Text(q.header.toUpperCase(), style: text.labelSmall?.copyWith(color: colors.accent)),
        Text(q.question, style: text.titleMedium),
        const SizedBox(height: 8),
        for (final o in q.options)
          _OptionTile(
            option: o,
            multi: q.multiSelect,
            selected: _picked[q.question]?.contains(o.label) ?? false,
            onTap: _sending
                ? null
                : () => setState(() {
                    final set = _picked.putIfAbsent(q.question, () => {});
                    if (!q.multiSelect) set.removeWhere((l) => l != o.label);
                    if (!set.remove(o.label)) set.add(o.label);
                  }),
          ),
        TextField(
          controller: _other(q.question),
          enabled: !_sending,
          decoration: const InputDecoration(labelText: 'Or write your own answer'),
          minLines: 1,
          maxLines: 4,
        ),
        const SizedBox(height: 16),
      ],
      OverflowBar(
        alignment: MainAxisAlignment.end,
        spacing: 8,
        overflowAlignment: OverflowBarAlignment.end,
        children: [
          TextButton(
            onPressed: _sending ? null : () => _send(CompanionRequest.skip()),
            child: const Text('Answer at the computer'),
          ),
          FilledButton(
            onPressed: _sending || !complete ? null : () => _send(CompanionRequest.answers(_answers)),
            child: const Text('Send'),
          ),
        ],
      ),
    ];
  }

  List<Widget> _permission(TextTheme text, AppColors colors) => [
    Text(_request.title, style: text.titleMedium),
    if (_request.description.isNotEmpty) ...[const SizedBox(height: 4), Text(_request.description)],
    const SizedBox(height: 8),
    _code(_request.detail, colors),
    const SizedBox(height: 8),
    TextField(
      controller: _reason,
      enabled: !_sending,
      decoration: const InputDecoration(labelText: 'Reason or instructions, if you deny'),
    ),
    const SizedBox(height: 12),
    OverflowBar(
      alignment: MainAxisAlignment.end,
      spacing: 8,
      overflowAlignment: OverflowBarAlignment.end,
      children: [
        OutlinedButton(
          onPressed: _sending ? null : () => _send(CompanionRequest.deny(_reason.text)),
          child: const Text('Deny'),
        ),
        TextButton(onPressed: _sending ? null : () => _send(CompanionRequest.skip()), child: const Text('Later')),
        FilledButton.icon(
          icon: const Icon(Icons.fingerprint),
          label: const Text('Allow'),
          onPressed: _sending ? null : () => _send(CompanionRequest.allow(), confirm: 'Allow ${_request.tool}'),
        ),
      ],
    ),
  ];

  List<Widget> _sudo(TextTheme text, AppColors colors) => [
    Text(_request.title, style: text.titleMedium),
    const SizedBox(height: 8),
    _code(_request.detail.isEmpty ? 'sudo' : _request.detail, colors),
    const SizedBox(height: 12),
    OverflowBar(
      alignment: MainAxisAlignment.end,
      spacing: 8,
      overflowAlignment: OverflowBarAlignment.end,
      children: [
        OutlinedButton(onPressed: _sending ? null : () => _send(CompanionRequest.skip()), child: const Text('Deny')),
        FilledButton.icon(
          icon: const Icon(Icons.fingerprint),
          label: const Text('Approve'),
          onPressed: _sending ? null : _approveRoot,
        ),
      ],
    ),
  ];
}

class _OptionTile extends StatelessWidget {
  const _OptionTile({required this.option, required this.multi, required this.selected, required this.onTap});

  final QuestionOption option;
  final bool multi;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = AppColorsTheme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Material(
        color: selected ? colors.accent.withValues(alpha: 0.16) : colors.raised,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: selected ? colors.accent : colors.outline),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                Icon(
                  multi
                      ? (selected ? Icons.check_box : Icons.check_box_outline_blank)
                      : (selected ? Icons.radio_button_checked : Icons.radio_button_off),
                  color: selected ? colors.accent : colors.muted,
                  size: 20,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(option.label, style: Theme.of(context).textTheme.bodyLarge),
                      if (option.description.isNotEmpty)
                        Text(option.description, style: TextStyle(color: colors.muted, fontSize: 13)),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Asks for a computer's root password once, with the choice to keep it
/// (encrypted in the vault, used only after a fingerprint).
class _RootPasswordDialog extends StatefulWidget {
  const _RootPasswordDialog({required this.machine});

  final String machine;

  static Future<(String, bool)?> ask(BuildContext context, String machine) => showDialog<(String, bool)>(
    context: context,
    builder: (_) => _RootPasswordDialog(machine: machine),
  );

  @override
  State<_RootPasswordDialog> createState() => _RootPasswordDialogState();
}

class _RootPasswordDialogState extends State<_RootPasswordDialog> {
  final _password = TextEditingController();
  bool _remember = true;

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  void _done() {
    if (_password.text.isEmpty) return;
    Navigator.pop(context, (_password.text, _remember));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text('Password for ${widget.machine}'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        TextField(
          controller: _password,
          autofocus: true,
          obscureText: true,
          decoration: const InputDecoration(labelText: 'sudo password'),
          onSubmitted: (_) => _done(),
        ),
        CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          value: _remember,
          onChanged: (on) => setState(() => _remember = on ?? false),
          title: const Text('Remember, unlock with fingerprint'),
        ),
      ],
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      FilledButton(onPressed: _done, child: const Text('Continue')),
    ],
  );
}
