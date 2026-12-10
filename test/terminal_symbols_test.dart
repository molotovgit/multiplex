import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:multiplex/ui/terminal/terminal_painter.dart';

void main() {
  test("the terminal falls back to the shipped symbol fonts for Claude's ⏺ ⎿ ✻", () {
    final metrics = CellMetrics.measure(family: 'JetBrainsMonoNerd', fontSize: 14, lineHeight: 1.2);
    expect(metrics.style.fontFamilyFallback, CellMetrics.symbolFallback);
    final pubspec = File('pubspec.yaml').readAsStringSync();
    for (final family in CellMetrics.symbolFallback) {
      expect(pubspec, contains('- family: $family\n'), reason: '$family is declared');
      final asset = RegExp('- family: $family\\n\\s+fonts:\\n\\s+- asset: (\\S+)').firstMatch(pubspec)!.group(1)!;
      expect(File(asset).existsSync(), isTrue, reason: '$asset ships');
    }
  });
}
