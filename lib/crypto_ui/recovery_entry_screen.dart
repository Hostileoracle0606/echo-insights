import 'package:flutter/material.dart';

import 'recovery_copy.dart';
import 'recovery_entry_controller.dart';
import 'recovery_widgets.dart';
import 'secure_screen.dart';

/// Type the 12 words on a new phone or after a reinstall (LM-91). Pops with
/// true once the key manager has restored this phone.
class RecoveryEntryScreen extends StatefulWidget {
  const RecoveryEntryScreen({super.key, required this.controller});

  final RecoveryEntryController controller;

  @override
  State<RecoveryEntryScreen> createState() => _RecoveryEntryScreenState();
}

class _RecoveryEntryScreenState extends State<RecoveryEntryScreen> {
  static const int _n = 12;
  late final List<TextEditingController> _texts;
  late final List<FocusNode> _focus;
  int _current = 0;

  RecoveryEntryController get c => widget.controller;

  @override
  void initState() {
    super.initState();
    _texts = [for (var i = 0; i < _n; i++) TextEditingController()];
    _focus = [
      for (var i = 0; i < _n; i++)
        FocusNode()
          ..addListener(() {
            if (_focus[i].hasFocus && _current != i) {
              setState(() => _current = i);
            }
          }),
    ];
  }

  @override
  void dispose() {
    for (final t in _texts) {
      t.dispose();
    }
    for (final f in _focus) {
      f.dispose();
    }
    super.dispose();
  }

  void _changed(int i, String text) {
    // A space finishes the word and moves on.
    if (text.contains(' ')) {
      final word = text.trim();
      _texts[i].value = TextEditingValue(
          text: word, selection: TextSelection.collapsed(offset: word.length));
      c.setWord(i, word);
      if (i + 1 < _n) _focus[i + 1].requestFocus();
      return;
    }
    c.setWord(i, text);
  }

  void _pick(int i, String word) {
    _texts[i].value = TextEditingValue(
        text: word, selection: TextSelection.collapsed(offset: word.length));
    c.setWord(i, word);
    if (i + 1 < _n) _focus[i + 1].requestFocus();
  }

  Future<void> _submit() async {
    final ok = await c.submit();
    if (ok && mounted) Navigator.of(context).maybePop(true);
  }

  @override
  Widget build(BuildContext context) {
    return SecureScreen(
      child: ListenableBuilder(
        listenable: c,
        builder: (context, _) {
          final suggestions = c.suggestionsFor(_current);
          return recoveryScaffold(
            context,
            title: RecoveryCopy.entryTitle,
            leading: IconButton(
              key: const Key('entryClose'),
              tooltip: RecoveryCopy.back,
              icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 20),
              onPressed: () => Navigator.of(context).maybePop(false),
            ),
            footer: suggestions.isEmpty
                ? null
                : Container(
                    key: const Key('suggestionBar'),
                    width: double.infinity,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
                    child: Wrap(
                      spacing: 8,
                      children: [
                        for (final s in suggestions)
                          ActionChip(
                            key: Key('suggestion-$s'),
                            label: Text(s),
                            onPressed: () => _pick(_current, s),
                          ),
                      ],
                    ),
                  ),
            children: [
              Text(RecoveryCopy.entryIntro, style: recoveryBodyStyle(context)),
              const SizedBox(height: 16),
              for (var i = 0; i < _n; i++) ...[
                WordField(
                  key: Key('entryField-$i'),
                  controller: _texts[i],
                  focusNode: _focus[i],
                  label: RecoveryCopy.entryFieldLabel(i + 1),
                  errorText: c.flagged.contains(i)
                      ? RecoveryCopy.entryWordNotInList
                      : null,
                  onChanged: (t) => _changed(i, t),
                  textInputAction:
                      i == _n - 1 ? TextInputAction.done : TextInputAction.next,
                ),
                const SizedBox(height: 10),
              ],
              if (c.error != null) RecoveryErrorText(c.error!),
              const SizedBox(height: 16),
              FilledButton(
                key: const Key('entrySubmit'),
                onPressed: c.busy ? null : _submit,
                child: const Text(RecoveryCopy.entrySubmit),
              ),
            ],
          );
        },
      ),
    );
  }
}
