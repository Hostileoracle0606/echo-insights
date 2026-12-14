import 'package:flutter/foundation.dart';

import '../crypto/lumen_crypto.dart';
import 'recovery_copy.dart';
import 'recovery_word_list.dart';

/// Re-entry of the 12 words on a new phone or after a reinstall (LM-91).
/// Per-word checks use only the public word list; whether the phrase is right
/// is for the key manager to say, as one answer.
class RecoveryEntryController extends ChangeNotifier {
  RecoveryEntryController({
    required KeyManager keyManager,
    required this.userId,
    required this.fetchBundle,
    this.wordList = const Bip39WordList(),
  }) : _keys = keyManager;

  final KeyManager _keys;
  final String userId;

  /// The account's key bundle from the server; null when there is none.
  final Future<KeyBundle?> Function() fetchBundle;
  final RecoveryWordList wordList;

  final List<String> _words = List<String>.filled(RecoveryPhrase.wordCount, '');
  bool _busy = false;
  bool _restored = false;
  String? _error;
  Set<int> _flagged = const {};

  bool get busy => _busy;
  bool get restored => _restored;

  /// Fixed copy for the last failure, or null.
  String? get error => _error;

  /// Positions whose text is not a recovery word (set by [submit]).
  Set<int> get flagged => _flagged;

  String wordAt(int i) => _words[i];

  void setWord(int i, String text) {
    _words[i] = text.trim().toLowerCase();
    if (_flagged.contains(i)) _flagged = {..._flagged}..remove(i);
    _error = null;
    notifyListeners();
  }

  List<String> suggestionsFor(int i) => wordList.suggest(_words[i]);

  bool get allFilled => _words.every((w) => w.isNotEmpty);

  Future<bool> submit() async {
    if (_busy || _restored) return false;
    if (!allFilled) {
      _error = RecoveryCopy.entryIncomplete;
      notifyListeners();
      return false;
    }
    final unknown = {
      for (var i = 0; i < _words.length; i++)
        if (!wordList.contains(_words[i])) i,
    };
    if (unknown.isNotEmpty) {
      _flagged = unknown;
      _error = RecoveryCopy.entryWordNotInList;
      notifyListeners();
      return false;
    }
    _busy = true;
    _error = null;
    notifyListeners();
    try {
      final phrase = RecoveryPhrase.fromWords(List.of(_words));
      final bundle = await fetchBundle();
      if (bundle == null) {
        _error = RecoveryCopy.entryNoJournal;
        return false;
      }
      await _keys.restoreFromPhrase(
          userId: userId, phrase: phrase, bundle: bundle);
      _restored = true;
      _clearWords();
      return true;
    } on KeyManagementException catch (e) {
      _error = switch (e.failure) {
        KeyFailure.invalidPhrase => RecoveryCopy.entryInvalid,
        KeyFailure.wrongPhrase => RecoveryCopy.entryWrongPhrase,
        KeyFailure.deviceLocked => RecoveryCopy.entryDeviceLocked,
        KeyFailure.secureEnclaveUnavailable => RecoveryCopy.entryUnavailable,
        _ => RecoveryCopy.entryFailed,
      };
      return false;
    } catch (_) {
      _error = RecoveryCopy.entryFailed;
      return false;
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  void _clearWords() {
    for (var i = 0; i < _words.length; i++) {
      _words[i] = '';
    }
  }

  @override
  void dispose() {
    _clearWords();
    super.dispose();
  }
}
