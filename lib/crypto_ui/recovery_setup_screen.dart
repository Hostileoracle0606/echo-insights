import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../screens/setup/key_explanation.dart';
import 'recovery_copy.dart';
import 'recovery_setup_controller.dart';
import 'recovery_widgets.dart';
import '../widgets/lumen_ui.dart';
import 'secure_screen.dart';

/// Writing the words down (LM-91): explanation, phrase, confirmation. Pops
/// with true when they were checked. The caller owns [controller].
class RecoverySetupScreen extends StatefulWidget {
  const RecoverySetupScreen({
    super.key,
    required this.controller,
    @visibleForTesting this.releaseMode = kReleaseMode,
  });

  final RecoverySetupController controller;

  /// Which explanation shows (see [RecoveryCopy.explanation]).
  final bool releaseMode;

  @override
  State<RecoverySetupScreen> createState() => _RecoverySetupScreenState();
}

class _RecoverySetupScreenState extends State<RecoverySetupScreen> {
  late final List<TextEditingController> _fields;

  RecoverySetupController get c => widget.controller;

  @override
  void initState() {
    super.initState();
    _fields = [
      for (var i = 0; i < c.confirmCount; i++) TextEditingController(),
    ];
  }

  @override
  void dispose() {
    for (final f in _fields) {
      f.dispose();
    }
    super.dispose();
  }

  Future<void> _submit() async {
    final ok = await c.submitConfirmation([for (final f in _fields) f.text]);
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).maybePop(true);
    } else {
      for (final f in _fields) {
        f.clear();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return SecureScreen(
      child: ListenableBuilder(
        listenable: c,
        builder: (context, _) => switch (c.step) {
          RecoverySetupStep.explain => _explain(context),
          RecoverySetupStep.phrase => _phrase(context),
          RecoverySetupStep.confirm => _confirm(context),
          RecoverySetupStep.done => const Scaffold(body: SizedBox.shrink()),
        },
      ),
    );
  }

  Widget _explain(BuildContext context) => KeyExplanation(
        copy: RecoveryCopy.explanation(releaseMode: widget.releaseMode),
        busy: c.busy,
        error: c.error,
        onContinue: c.start,
        onBack: () => Navigator.of(context).maybePop(false),
      );

  Widget _phrase(BuildContext context) {
    return recoveryScaffold(
      context,
      title: RecoveryCopy.phraseTitle,
      footer: _Footer(
        child: LumenButton(
          key: const Key('phraseContinue'),
          label: RecoveryCopy.phraseContinue,
          onPressed: c.continueToConfirm,
        ),
      ),
      children: [
        Text(RecoveryCopy.phraseHint, style: recoveryBodyStyle(context)),
        const SizedBox(height: 16),
        PhraseGrid(words: c.words),
        const SizedBox(height: 16),
        const LossWarning(),
      ],
    );
  }

  Widget _confirm(BuildContext context) {
    return recoveryScaffold(
      context,
      title: RecoveryCopy.confirmTitle,
      footer: _Footer(
        child: LumenButton(
          key: const Key('confirmSubmit'),
          label: RecoveryCopy.confirmSubmit,
          busy: c.busy,
          onPressed: _submit,
        ),
      ),
      children: [
        Text(RecoveryCopy.confirmIntro, style: recoveryBodyStyle(context)),
        const SizedBox(height: 16),
        for (var i = 0; i < c.confirmPositions.length; i++) ...[
          WordField(
            key: Key('confirmField-$i'),
            controller: _fields[i],
            label: RecoveryCopy.confirmFieldLabel(c.confirmPositions[i] + 1),
            onChanged: (_) {},
            textInputAction: i == c.confirmPositions.length - 1
                ? TextInputAction.done
                : TextInputAction.next,
          ),
          const SizedBox(height: 12),
        ],
        if (c.confirmWrong) const RecoveryErrorText(RecoveryCopy.confirmWrong),
        if (c.error != null) RecoveryErrorText(c.error!),
        const SizedBox(height: 16),
        const LossWarning(),
        const SizedBox(height: 8),
        LumenLink(
          key: const Key('confirmShowAgain'),
          label: RecoveryCopy.confirmShowAgain,
          onPressed: c.busy ? null : c.showWordsAgain,
        ),
      ],
    );
  }
}

/// The step's button, always in reach below what scrolls.
class _Footer extends StatelessWidget {
  const _Footer({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(24, 10, 24, 14),
        child: child,
      );
}
