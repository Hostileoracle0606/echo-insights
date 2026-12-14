import 'package:flutter/material.dart';

import '../security/app_lock_provider.dart';
import 'recovery_copy.dart';
import 'recovery_show_controller.dart';
import 'recovery_widgets.dart';
import 'secure_screen.dart';

/// Builds the "reauth" function for [RecoveryShowController] from LM-47's
/// re-auth (`requireReauth`, Face ID then passcode, whether or not the app
/// lock is on).
Future<bool> Function(String reason) appReauth(BuildContext context) =>
    (reason) => requireReauth(context, reason: reason);

/// "Show my recovery phrase" (LM-91). The words appear only after re-auth and
/// are hidden again when the app leaves the foreground or the person taps Hide.
class RecoveryShowScreen extends StatefulWidget {
  const RecoveryShowScreen({super.key, required this.controller});

  final RecoveryShowController controller;

  @override
  State<RecoveryShowScreen> createState() => _RecoveryShowScreenState();
}

class _RecoveryShowScreenState extends State<RecoveryShowScreen>
    with WidgetsBindingObserver {
  RecoveryShowController get c => widget.controller;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // The Face ID sheet makes the app inactive: that is before any words are
    // out, so hiding on inactive is safe and also covers the app switcher.
    if (state != AppLifecycleState.resumed) c.hide();
  }

  @override
  Widget build(BuildContext context) {
    return SecureScreen(
      child: ListenableBuilder(
        listenable: c,
        builder: (context, _) => recoveryScaffold(
          context,
          title: RecoveryCopy.showTitle,
          leading: IconButton(
            key: const Key('showClose'),
            tooltip: RecoveryCopy.back,
            icon: const Icon(Icons.arrow_back),
            onPressed: () => Navigator.of(context).maybePop(),
          ),
          children: [
            Text(RecoveryCopy.showIntro, style: recoveryBodyStyle(context)),
            const SizedBox(height: 16),
            if (c.revealed) ...[
              PhraseGrid(words: c.words),
              const SizedBox(height: 16),
              const LossWarning(),
              const SizedBox(height: 16),
              OutlinedButton(
                key: const Key('showHide'),
                onPressed: c.hide,
                child: const Text(RecoveryCopy.showHide),
              ),
            ] else
              FilledButton(
                key: const Key('showReveal'),
                onPressed: c.busy ? null : c.reveal,
                child: const Text(RecoveryCopy.showReveal),
              ),
            if (c.error != null) RecoveryErrorText(c.error!),
          ],
        ),
      ),
    );
  }
}
