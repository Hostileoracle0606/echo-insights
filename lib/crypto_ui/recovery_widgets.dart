import 'package:flutter/material.dart';

import '../theme/lumen_colors.dart';
import '../theme/lumen_text.dart';
import 'recovery_copy.dart';

TextStyle recoveryBodyStyle(BuildContext context) => TextStyle(
      fontFamily: LumenText.sansFontFamily,
      fontSize: 15,
      height: 1.45,
      color: context.lumenColors.ink,
    );

/// The permanent-loss warning, as a block. Same words everywhere it shows.
class LossWarning extends StatelessWidget {
  const LossWarning({super.key});

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    return Container(
      key: const Key('lossWarning'),
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: colors.amberSoft,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: colors.border),
      ),
      child: Text(
        RecoveryCopy.lossWarning,
        style: recoveryBodyStyle(context).copyWith(fontWeight: FontWeight.w600),
      ),
    );
  }
}

/// The 12 words, numbered. Plain [Text] inside a disabled selection area: no
/// selecting, no copy menu. The phrase is never put on the clipboard.
class PhraseGrid extends StatelessWidget {
  const PhraseGrid({super.key, required this.words});

  final List<String> words;

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    final style = recoveryBodyStyle(context)
        .copyWith(fontSize: 17, fontWeight: FontWeight.w600);
    return SelectionContainer.disabled(
      child: Container(
        key: const Key('phraseGrid'),
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: colors.card,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: colors.border),
        ),
        child: Wrap(
          runSpacing: 10,
          children: [
            for (var i = 0; i < words.length; i++)
              FractionallySizedBox(
                widthFactor: 0.5,
                child: SizedBox(
                  width: 150,
                  child: Text('${i + 1}. ${words[i]}',
                      key: Key('phraseWord-$i'), style: style),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// A text field for one recovery word: no suggestions from the keyboard, no
/// autocorrect, no selection and no paste/copy menu.
class WordField extends StatelessWidget {
  const WordField({
    super.key,
    required this.label,
    required this.onChanged,
    this.controller,
    this.focusNode,
    this.errorText,
    this.onSubmitted,
    this.textInputAction = TextInputAction.next,
  });

  final String label;
  final ValueChanged<String> onChanged;
  final TextEditingController? controller;
  final FocusNode? focusNode;
  final String? errorText;
  final ValueChanged<String>? onSubmitted;
  final TextInputAction textInputAction;

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: controller,
      focusNode: focusNode,
      onChanged: onChanged,
      onSubmitted: onSubmitted,
      textInputAction: textInputAction,
      autocorrect: false,
      enableSuggestions: false,
      enableInteractiveSelection: false,
      contextMenuBuilder: (_, __) => const SizedBox.shrink(),
      textCapitalization: TextCapitalization.none,
      autofillHints: null,
      style: recoveryBodyStyle(context),
      decoration: InputDecoration(
        labelText: label,
        errorText: errorText,
        isDense: true,
      ),
    );
  }
}

class RecoveryErrorText extends StatelessWidget {
  const RecoveryErrorText(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 12),
        child: Text(
          text,
          key: const Key('recoveryError'),
          style: recoveryBodyStyle(context)
              .copyWith(color: context.lumenColors.destructive),
        ),
      );
}

Widget recoveryScaffold(
  BuildContext context, {
  required String title,
  required List<Widget> children,
  Widget? leading,
  Widget? footer,
}) {
  final colors = context.lumenColors;
  return Scaffold(
    backgroundColor: colors.paper,
    appBar: AppBar(
      backgroundColor: colors.paper,
      elevation: 0,
      title: Text(title),
      automaticallyImplyLeading: false,
      leading: leading,
    ),
    body: SafeArea(
      child: Column(
        children: [
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
              children: children,
            ),
          ),
          if (footer != null) footer,
        ],
      ),
    ),
  );
}
