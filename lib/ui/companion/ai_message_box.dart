import 'package:flutter/material.dart';

import '../../app/theme.dart';

/// The one box the phone writes to an AI with. A running AI's screen, a
/// question's own answer, the instructions sent with a denial and a new
/// prompt for a computer's agent all use it, so they look and behave the
/// same: a rounded box that grows to five lines, and a round send button
/// beside it that wakes up once something is typed.
class AiMessageBox extends StatefulWidget {
  const AiMessageBox({
    super.key,
    required this.controller,
    required this.hint,
    this.onSend,
    this.sendLabel = 'Send',
    this.enabled = true,
    this.ready = true,
    this.sending = false,
  });

  final TextEditingController controller;
  final String hint;

  /// Sends what is typed. Without it the box has no button: what is typed
  /// goes with another button (a form of several questions).
  final void Function(String text)? onSend;

  /// What the send button does, for its tooltip and screen readers.
  final String sendLabel;
  final bool enabled;

  /// Whether a send may go now: the box takes typing while the AI is busy,
  /// and the button waits until it is free.
  final bool ready;

  /// Shows the button busy and keeps a second send from starting.
  final bool sending;

  @override
  State<AiMessageBox> createState() => _AiMessageBoxState();
}

class _AiMessageBoxState extends State<AiMessageBox> {
  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_changed);
  }

  @override
  void didUpdateWidget(AiMessageBox old) {
    super.didUpdateWidget(old);
    if (old.controller != widget.controller) {
      old.controller.removeListener(_changed);
      widget.controller.addListener(_changed);
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_changed);
    super.dispose();
  }

  void _changed() => setState(() {});

  bool get _canSend => widget.enabled && widget.ready && !widget.sending && widget.controller.text.trim().isNotEmpty;

  void _send() {
    if (!_canSend) return;
    widget.onSend!(widget.controller.text.trim());
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppColorsTheme.of(context);
    final round = BorderRadius.circular(22);
    OutlineInputBorder edge(Color color) => OutlineInputBorder(borderRadius: round, borderSide: BorderSide(color: color));
    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Expanded(
          child: TextField(
            controller: widget.controller,
            enabled: widget.enabled && !widget.sending,
            minLines: 1,
            maxLines: 5,
            textCapitalization: TextCapitalization.sentences,
            decoration: InputDecoration(
              hintText: widget.hint,
              filled: true,
              fillColor: colors.raised,
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              border: edge(colors.outline),
              enabledBorder: edge(colors.outline),
              disabledBorder: edge(colors.outline.withValues(alpha: 0.5)),
              focusedBorder: edge(colors.accent),
            ),
          ),
        ),
        if (widget.onSend != null) ...[
          const SizedBox(width: 8),
          SizedBox.square(
            dimension: 44,
            child: widget.sending
                ? const Padding(padding: EdgeInsets.all(12), child: CircularProgressIndicator(strokeWidth: 2.5))
                : IconButton.filled(
                    tooltip: widget.sendLabel,
                    onPressed: _canSend ? _send : null,
                    icon: const Icon(Icons.arrow_upward),
                  ),
          ),
        ],
      ],
    );
  }
}
