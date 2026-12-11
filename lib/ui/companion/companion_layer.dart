import 'package:flutter/material.dart';

import '../../app/app_scope.dart';
import '../../app/theme.dart';
import '../../companion/companion_scope.dart';
import 'inbox_sheet.dart';
import 'hindsight_setup_screen.dart';

/// Opens the AI memory (Hindsight) setup once, the first time the unlocked
/// app shows: the first step of the AI tab's guided setup. Sits inside the lock, so nothing shows before unlocking.
class CompanionFirstRun extends StatefulWidget {
  const CompanionFirstRun({super.key, required this.child});

  final Widget child;

  @override
  State<CompanionFirstRun> createState() => _CompanionFirstRunState();
}

class _CompanionFirstRunState extends State<CompanionFirstRun> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || CompanionScope.read(context) == null) return;
      if (!AppScope.store(context).companion.onboarded) HindsightSetupScreen.open(context, firstRun: true);
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// A small pill at the top of every screen while an AI waits for an answer. It
/// says only how many, so nothing private shows over a locked app; the
/// sheet behind it asks to unlock first when app lock is on.
class InboxPill extends StatelessWidget {
  const InboxPill({super.key, required this.navigatorKey, required this.child});

  final GlobalKey<NavigatorState> navigatorKey;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final count = CompanionScope.maybeOf(context)?.pending.length ?? 0;
    final colors = AppColorsTheme.of(context);
    return Stack(
      children: [
        child,
        ValueListenableBuilder(
          valueListenable: InboxSheet.showing,
          builder: (context, sheets, pill) => sheets == 0 && count > 0 ? pill! : const SizedBox.shrink(),
          // In the middle of the title row, which titles (on the left) and
          // actions (on the right) leave free. Not at the bottom: that has
          // the keyboard (Multiplex's own is part of the screen) and the
          // Add button.
          child: Positioned(
            left: 0,
            right: 0,
            top: MediaQuery.paddingOf(context).top,
            height: kToolbarHeight,
            child: Center(
              child: Material(
                color: colors.accent,
                shape: const StadiumBorder(),
                elevation: 6,
                child: InkWell(
                  customBorder: const StadiumBorder(),
                  onTap: () {
                    final nav = navigatorKey.currentContext;
                    if (nav != null) InboxSheet.open(nav);
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.smart_toy_outlined, color: colors.onAccent, size: 16),
                        const SizedBox(width: 6),
                        Text(
                          count == 1 ? 'Your AI needs you' : 'Your AI needs you · $count',
                          style: TextStyle(color: colors.onAccent, fontSize: 13, fontWeight: FontWeight.w600),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
