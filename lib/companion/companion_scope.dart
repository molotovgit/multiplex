import 'package:flutter/widgets.dart';

import 'companion_service.dart';

/// Hands the [CompanionService] to the screens. Screens built without one
/// (most tests) simply leave the companion out.
class CompanionScope extends InheritedNotifier<CompanionService> {
  const CompanionScope({super.key, required CompanionService service, required super.child}) : super(notifier: service);

  /// The service, redrawing [context] when questions come and go.
  static CompanionService? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<CompanionScope>()?.notifier;

  /// The service, without redrawing.
  static CompanionService? read(BuildContext context) =>
      context.getInheritedWidgetOfExactType<CompanionScope>()?.notifier;
}
