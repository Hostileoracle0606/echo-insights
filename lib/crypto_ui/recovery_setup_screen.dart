import 'package:flutter/material.dart';

import 'recovery_copy.dart';
import 'recovery_setup_controller.dart';
import 'recovery_widgets.dart';
import 'secure_screen.dart';

/// The setup flow (LM-91): explanation, phrase, confirmation. Pops with true
/// when setup finished. The caller owns [controller] (build it with the key
/// manager, the user id and the upload for [RecoverySetupController.onComplete]).
class RecoverySetupScreen extends StatefulWidget {
  const RecoverySetupScreen({super.key, required this.controller});

  final RecoverySetupController controller;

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

  Widget _explain(BuildContext context) {
    final body = recoveryBodyStyle(context);
    return recoveryScaffold(
      context,
      title: RecoveryCopy.explainTitle,
      children: [
        for (final p in RecoveryCopy.explainParagraphs) ...[
          Text(p, style: body),
          const SizedBox(height: 12),
        ],
        const LossWarning(),
        const SizedBox(height: 20),
        FilledButton(
          key: const Key('explainContinue'),
          onPressed: c.busy ? null : c.start,
          child: const Text(RecoveryCopy.explainContinue),
        ),
        TextButton(
          key: const Key('explainBack'),
          onPressed: () => Navigator.of(context).maybePop(false),
          child: const Text(RecoveryCopy.explainBack),
        ),
        if (c.error != null) RecoveryErrorText(c.error!),
      ],
    );
  }

  Widget _phrase(BuildContext context) {
    return recoveryScaffold(
      context,
      title: RecoveryCopy.phraseTitle,
      children: [
        Text(RecoveryCopy.phraseHint, style: recoveryBodyStyle(context)),
        const SizedBox(height: 16),
        PhraseGrid(words: c.words),
        const SizedBox(height: 16),
        const LossWarning(),
        const SizedBox(height: 20),
        FilledButton(
          key: const Key('phraseContinue'),
          onPressed: c.continueToConfirm,
          child: const Text(RecoveryCopy.phraseContinue),
        ),
      ],
    );
  }

  Widget _confirm(BuildContext context) {
    return recoveryScaffold(
      context,
      title: RecoveryCopy.confirmTitle,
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
        const SizedBox(height: 20),
        FilledButton(
          key: const Key('confirmSubmit'),
          onPressed: c.busy ? null : _submit,
          child: const Text(RecoveryCopy.confirmSubmit),
        ),
        TextButton(
          key: const Key('confirmShowAgain'),
          onPressed: c.busy ? null : c.showWordsAgain,
          child: const Text(RecoveryCopy.confirmShowAgain),
        ),
      ],
    );
  }
}
