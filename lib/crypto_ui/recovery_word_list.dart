// GAP (reported in docs/superpowers/plans/2026-12-lm-91-results.md):
// lib/crypto/lumen_crypto.dart does not export the BIP-39 word list, which
// autocomplete needs. This is the ONE import from lib/crypto/src outside the
// module. A one-line `export` in lumen_crypto.dart would remove it.
import '../crypto/src/bip39_wordlist.dart' show bip39EnglishWords;

/// The words a recovery phrase can be made of, for autocomplete and
/// "is this a real word" checks. Knowing a word is on the list says nothing
/// about the phrase.
abstract interface class RecoveryWordList {
  bool contains(String word);

  /// Words that start with [prefix] (any case), in list order, at most
  /// [limit]. Empty for an empty prefix.
  List<String> suggest(String prefix, {int limit = 5});
}

class Bip39WordList implements RecoveryWordList {
  const Bip39WordList();

  static final Set<String> _set = bip39EnglishWords.toSet();

  @override
  bool contains(String word) => _set.contains(word.trim().toLowerCase());

  @override
  List<String> suggest(String prefix, {int limit = 5}) {
    final p = prefix.trim().toLowerCase();
    if (p.isEmpty) return const [];
    return [
      for (final w in bip39EnglishWords)
        if (w.startsWith(p)) w,
    ].take(limit).toList();
  }
}
