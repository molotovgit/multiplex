import 'package:flutter/material.dart';

import '../settings/settings_widgets.dart';

/// What [RootPasswordDialog] returns. An empty [password] means "forget the
/// saved one".
typedef RootPasswordAnswer = ({String password, bool remember});

/// Asks for a computer's root (sudo) password. It is kept encrypted in the
/// vault and handed to sudo only after a fingerprint.
class RootPasswordDialog extends StatefulWidget {
  const RootPasswordDialog({super.key, required this.machine, this.offerRemember = false, this.canForget = false});

  final String machine;

  /// Shows "Remember" (from the inbox); otherwise the password is saved.
  final bool offerRemember;

  /// Offers to forget a saved password.
  final bool canForget;

  static Future<RootPasswordAnswer?> ask(
    BuildContext context,
    String machine, {
    bool offerRemember = false,
    bool canForget = false,
  }) => showDialog<RootPasswordAnswer>(
    context: context,
    builder: (_) => RootPasswordDialog(machine: machine, offerRemember: offerRemember, canForget: canForget),
  );

  @override
  State<RootPasswordDialog> createState() => _RootPasswordDialogState();
}

class _RootPasswordDialogState extends State<RootPasswordDialog> {
  final _password = TextEditingController();
  bool _remember = true;

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  void _done() {
    if (_password.text.isEmpty) return;
    Navigator.pop(context, (password: _password.text, remember: _remember || !widget.offerRemember));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    // Scrolls when the keyboard leaves little room.
    scrollable: true,
    title: Text('Root password for ${widget.machine}'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const HelpText('When sudo on this computer needs the password, in a terminal or from an AI, the phone asks for your fingerprint and fills this in.'),
        const SizedBox(height: 12),
        TextField(
          controller: _password,
          autofocus: true,
          obscureText: true,
          decoration: const InputDecoration(labelText: 'sudo password'),
          onSubmitted: (_) => _done(),
        ),
        if (widget.offerRemember)
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            value: _remember,
            onChanged: (on) => setState(() => _remember = on ?? false),
            title: const Text('Remember, unlock with fingerprint'),
          ),
      ],
    ),
    actions: [
      if (widget.canForget)
        TextButton(
          onPressed: () => Navigator.pop(context, (password: '', remember: false)),
          child: const Text('Forget'),
        ),
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      FilledButton(onPressed: _done, child: const Text('Save')),
    ],
  );
}
