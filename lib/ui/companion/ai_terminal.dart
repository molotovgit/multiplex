import 'package:flutter/material.dart';

import '../../app/app_scope.dart';
import '../../companion/companion_agent.dart';
import '../../companion/companion_scope.dart';
import '../../companion/live_sessions.dart';
import '../../data/models.dart';
import '../../platform/incoming_actions.dart';
import '../../sessions/session_manager.dart';
import '../common/widgets.dart';
import '../hosts/host_connector.dart';
import '../terminal/terminal_screen.dart';

/// Runs [command] in a new terminal on [session]'s computer and shows it.
typedef RunInTerminal = Future<void> Function(BuildContext context, LiveSession session, String command);

/// Every way the phone opens an AI lands in the same place: a real terminal
/// on its computer, the one Continue work opens. An AI running in tmux is
/// attached there; one that stopped is continued where it left off.
abstract final class AiTerminal {
  static Future<void> run(BuildContext context, LiveSession session, String command) async {
    final terminal = await AppScope.sessions(context).openTerminal(session);
    terminal.type('$command\r');
    if (context.mounted) await TerminalScreen.open(context, session, terminal);
  }

  /// The command that shows [ai] in a terminal: the computer's own, or the
  /// usual one for Multiplex's tmux.
  static String attachCommand(RunningAi ai) =>
      ai.attach.isNotEmpty ? ai.attach : 'tmux -L multiplex attach -t ${CompanionAgent.quote('=${ai.key}')}';

  /// Shows [ai], running in tmux, in a terminal.
  static Future<void> attach(BuildContext context, LiveSession session, RunningAi ai, {RunInTerminal? runner}) =>
      (runner ?? run)(context, session, attachCommand(ai));

  /// Opens the AI a "finished" notification was about: attached when it
  /// still runs in tmux there, otherwise continued from where it stopped.
  static Future<void> openFinished(
    BuildContext context,
    Host host,
    OpenAiAction action, {
    Future<LiveSession?> Function(BuildContext context, Host host)? connect,
    CompanionAgent Function(LiveSession session)? agentFor,
    RunInTerminal? runner,
  }) async {
    final agentOf = agentFor ?? CompanionScope.read(context)?.agentFor;
    if (agentOf == null || (agentFor == null && !AppScope.store(context).companion.isMachine(host.id))) {
      Toast.show(context, 'AI is not set up on ${host.title} any more.');
      return;
    }
    final session = await (connect ?? HostConnector.connect)(context, host);
    if (session == null || !context.mounted) return;
    final agent = agentOf(session);
    final String command;
    final busy = _Busy.show(context, 'Opening it on ${host.title}…');
    try {
      RunningAi? running;
      try {
        running = (await agent.live()).where((a) => a.sessionId == action.sessionId).firstOrNull;
      } on AgentError {
        // Messages from the phone are off there: it can still be continued.
      }
      command = running != null ? attachCommand(running) : await agent.prepareSession(action.sessionId);
    } catch (e) {
      busy.close();
      if (context.mounted) Toast.show(context, 'Could not open it: $e');
      return;
    }
    busy.close();
    if (context.mounted) await (runner ?? run)(context, session, command);
  }
}

/// A small "working on it" dialog that the caller closes.
class _Busy {
  _Busy(this._navigator);

  final NavigatorState _navigator;
  bool _open = true;

  static _Busy show(BuildContext context, String text) {
    final navigator = Navigator.of(context, rootNavigator: true);
    final busy = _Busy(navigator);
    showDialog<void>(
      context: context,
      useRootNavigator: true,
      barrierDismissible: false,
      builder: (_) => PopScope(
        canPop: false,
        child: AlertDialog(
          content: Row(
            children: [
              const SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2.5)),
              const SizedBox(width: 16),
              Expanded(child: Text(text)),
            ],
          ),
        ),
      ),
    ).whenComplete(() => busy._open = false);
    return busy;
  }

  void close() {
    if (_open) _navigator.pop();
    _open = false;
  }
}
