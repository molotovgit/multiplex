import 'package:flutter/material.dart';

import '../terminal/key_bar_items.dart';
import 'key_cap.dart';
import 'key_face.dart';
import 'key_spec.dart';
import 'keyboard_engine.dart';
import 'keyboard_settings.dart';
import 'keyboard_style.dart';

/// A row of keys sharing the width by their units. Rows shorter than ten
/// units are centred.
class KeyRow extends StatelessWidget {
  const KeyRow({super.key, required this.keys, required this.engine, required this.look});

  final List<KeySpec> keys;
  final KeyboardEngine engine;
  final KeyLook look;

  /// A full row is this many key units wide.
  static const units = 10.0;

  /// Units become flex values with this precision.
  static const _scale = 120;

  @override
  Widget build(BuildContext context) {
    final split = KeyboardSplit.gapOf(context);
    if (split > 0) return _split(split);
    final used = keys.fold<double>(0, (sum, k) => sum + k.width);
    final side = ((units - used) / 2 * _scale).round();
    return SizedBox(
      height: look.metrics.rowHeight,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (side > 0) Spacer(flex: side),
          for (final key in keys)
            Expanded(
              flex: (key.width * _scale).round(),
              child: KeyCap(spec: key, engine: engine, look: look),
            ),
          if (side > 0) Spacer(flex: side),
        ],
      ),
    );
  }

  /// Two halves with [gap] key units between them, one for each thumb.
  /// The halves meet at the middle of the row's keys; a wide key there
  /// (the space bar) is cut in two, so each thumb has a part of it.
  Widget _split(double gap) {
    final used = keys.fold<double>(0, (sum, k) => sum + k.width);
    final side = ((units - used) / 2 * _scale).round();
    final half = used / 2;
    final left = <Widget>[], right = <Widget>[];
    var at = 0.0;
    Widget cap(KeySpec k, double width) => Expanded(
      flex: (width * _scale).round(),
      child: KeyCap(spec: k, engine: engine, look: look),
    );
    for (final key in keys) {
      final end = at + key.width;
      if (end <= half + 0.01) {
        left.add(cap(key, key.width));
      } else if (at >= half - 0.01) {
        right.add(cap(key, key.width));
      } else if (key.width >= 2) {
        left.add(cap(key, half - at));
        right.add(cap(key, end - half));
      } else {
        (half - at >= end - half ? left : right).add(cap(key, key.width));
      }
      at = end;
    }
    return SizedBox(
      height: look.metrics.rowHeight,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (side > 0) Spacer(flex: side),
          ...left,
          Spacer(flex: (gap * _scale).round()),
          ...right,
          if (side > 0) Spacer(flex: side),
        ],
      ),
    );
  }
}

/// Tells the key rows below to part in two halves.
class KeyboardSplit extends InheritedWidget {
  const KeyboardSplit({super.key, required this.gap, required super.child});

  /// The space between the halves, in key units; 0 = not split.
  final double gap;

  /// The keys part for the thumbs: sideways on a phone, or always when
  /// asked for. The wider the screen, the wider the gap (in key units);
  /// upright, a narrow gap keeps the keys wide enough to hit.
  static double gapFor(KeyboardSplitMode mode, Size size) {
    final sideways = size.width > size.height && size.width >= 560;
    if (sideways && mode != KeyboardSplitMode.off) return size.width >= 900 ? 4 : 3;
    if (mode == KeyboardSplitMode.always) return 1.5;
    return 0;
  }

  static double gapOf(BuildContext context) => context.dependOnInheritedWidgetOfExactType<KeyboardSplit>()?.gap ?? 0;

  @override
  bool updateShouldNotify(KeyboardSplit old) => old.gap != gap;
}

/// The terminal row on top: the user's key bar keys in their order
/// (scrolling sideways when they do not fit), then the fixed "system
/// keyboard" and "hide" keys.
class TerminalTopRow extends StatelessWidget {
  const TerminalTopRow({super.key, required this.keyBarIds, required this.engine, required this.look});

  final List<String> keyBarIds;
  final KeyboardEngine engine;
  final KeyLook look;

  static final _system = KeySpec.command(KeyCommand.systemKeyboard, 'Keyboard', Icons.language, 'Use the system keyboard');
  static final _hide = KeySpec.command(KeyCommand.hide, 'Hide', Icons.keyboard_hide_outlined, 'Hide the keyboard');

  /// Ctrl and Alt must be reachable next to the letters, so they are
  /// added at the front when the user's bar leaves them out.
  static List<KeySpec> keysFor(List<String> ids) {
    final items = KeyBarItems.resolve(ids);
    final missing = [
      for (final id in const ['ctrl', 'alt'])
        if (!ids.contains(id)) KeyBarItems.byId(id)!,
    ];
    return [
      for (final item in [...missing, ...items]) KeySpec.fromBarItem(item),
    ];
  }

  static double widthOf(KeySpec key) => key.icon != null || key.label.length <= 2 ? KeyboardMetrics.topKeyWidth : KeyboardMetrics.topKeyWideWidth;

  /// How much to widen or narrow the keys so the row ends on a whole key
  /// instead of half a key at the edge: the scale that fits a whole number
  /// of them, closest to their own size. When they all fit, they fill the
  /// row.
  static double fitScale(List<double> widths, double space) {
    if (widths.isEmpty || space <= 0) return 1;
    var used = 0.0, count = 0;
    while (count < widths.length && used + widths[count] <= space) {
      used += widths[count++];
    }
    if (count == widths.length) return space / used;
    final wider = count == 0 ? double.infinity : space / used;
    final narrower = space / (used + widths[count]);
    return (wider - 1).abs() <= (1 - narrower).abs() ? wider : narrower;
  }

  @override
  Widget build(BuildContext context) {
    final keys = keysFor(keyBarIds);
    return SizedBox(
      height: look.metrics.rowHeight,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final scale = fitScale([for (final key in keys) widthOf(key)], constraints.maxWidth);
                return ListView(
                  scrollDirection: Axis.horizontal,
                  children: [
                    for (final key in keys)
                      SizedBox(
                        width: widthOf(key) * scale,
                        child: KeyCap(spec: key, engine: engine, look: look, inScrollingRow: true),
                      ),
                  ],
                );
              },
            ),
          ),
          for (final key in [_system, _hide])
            SizedBox(
              width: KeyboardMetrics.topKeyWidth,
              child: KeyCap(spec: key, engine: engine, look: look),
            ),
        ],
      ),
    );
  }
}
