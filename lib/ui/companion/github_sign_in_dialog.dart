import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app/theme.dart';
import '../../companion/github_sign_in.dart';
import '../common/widgets.dart';
import '../settings/settings_widgets.dart';

/// Signs in to GitHub with a short code, then makes the private sessions
/// repository and gives it [publicKey]. Pops with owner/name, or null.
class GitHubSignInDialog extends StatefulWidget {
  const GitHubSignInDialog({super.key, required this.publicKey, this.signIn, this.open});

  final String publicKey;
  final GitHubSignIn? signIn;

  /// Opens the GitHub page (the browser by default).
  final Future<void> Function(Uri)? open;

  static Future<String?> run(BuildContext context, {required String publicKey, GitHubSignIn? signIn}) =>
      showDialog<String>(
        context: context,
        barrierDismissible: false,
        builder: (_) => GitHubSignInDialog(publicKey: publicKey, signIn: signIn),
      );

  @override
  State<GitHubSignInDialog> createState() => _GitHubSignInDialogState();
}

class _GitHubSignInDialogState extends State<GitHubSignInDialog> {
  late final GitHubSignIn _signIn = widget.signIn ?? GitHubSignIn();
  DeviceCode? _code;
  String _step = 'Asking GitHub for a code…';
  String? _error;
  bool _cancelled = false;

  @override
  void initState() {
    super.initState();
    _go();
  }

  @override
  void dispose() {
    _cancelled = true;
    super.dispose();
  }

  Future<void> _go() async {
    setState(() {
      _error = null;
      _code = null;
      _step = 'Asking GitHub for a code…';
    });
    try {
      final code = await _signIn.start();
      if (!mounted) return;
      setState(() {
        _code = code;
        _step = 'Waiting for you to approve on GitHub…';
      });
      final token = await _signIn.approved(code, cancelled: () => _cancelled);
      if (token == null || !mounted) return;
      setState(() => _step = 'Making the private repository…');
      final repo = await _signIn.prepareRepository(token, publicKey: widget.publicKey);
      if (mounted) Navigator.pop(context, repo);
    } on GitHubSignInException catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  Future<void> _copyAndOpen(DeviceCode code) async {
    Toast.copy(context, code.userCode, what: 'Code copied');
    final open = widget.open ?? (uri) => launchUrl(uri, mode: LaunchMode.externalApplication);
    await open(code.verificationUri);
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppColorsTheme.of(context);
    final text = Theme.of(context).textTheme;
    final code = _code;
    final error = _error;
    return AlertDialog(
      title: const Text('Sign in with GitHub'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const HelpText(
            'Multiplex makes a private repository (claude-memory) for your AI sessions and gives it a key that '
            'reaches only that repository. The sign-in is used once and not kept.',
          ),
          const SizedBox(height: 16),
          if (code != null && error == null) ...[
            Text('Enter this code on GitHub', style: text.labelLarge),
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.symmetric(vertical: 14),
              decoration: BoxDecoration(color: colors.raised, borderRadius: BorderRadius.circular(10)),
              alignment: Alignment.center,
              child: MonoText(code.userCode, selectable: true, style: text.headlineSmall),
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              icon: const Icon(Icons.open_in_new),
              label: const Text('Copy code and open GitHub'),
              onPressed: () => _copyAndOpen(code),
            ),
            const SizedBox(height: 8),
            // A keyboard's clipboard suggestion types only the first letter
            // into GitHub's boxes (seen with Samsung's); a real paste fills all.
            const HelpText('On GitHub, hold the first box and choose Paste, or type the code.'),
            const SizedBox(height: 16),
          ],
          if (error != null)
            NoticeBox(tone: NoticeTone.error, text: error)
          else
            Row(
              children: [
                const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                const SizedBox(width: 12),
                Expanded(child: Text(_step, style: text.bodyMedium)),
              ],
            ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        if (error != null) FilledButton(onPressed: _go, child: const Text('Try again')),
      ],
    );
  }
}
