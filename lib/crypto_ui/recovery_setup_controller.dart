import 'dart:math';

import 'package:flutter/foundation.dart';

import '../crypto/lumen_crypto.dart';
import 'recovery_copy.dart';

enum RecoverySetupStep { explain, phrase, confirm, done }

/// Setup flow state (LM-91): explanation, the phrase shown once, then a
/// confirmation that must pass before [onComplete] runs. No widgets here.
///
/// The phrase lives in this object only between [start] and completion; it is
/// never written, logged or copied. Nothing here prints.
class RecoverySetupController extends ChangeNotifier {
  RecoverySetupController({
    required KeyManager keyManager,
    required this.userId,
    required this.onComplete,
    Random? random,
    this.confirmCount = 3,
  })  : _keys = keyManager,
        _random = random ?? Random.secure();

  final KeyManager _keys;
  final String userId;

  /// Called once, after the confirmation is right, with the new account keys
  /// (the bundle to upload; the phrase is cleared right after).
  final Future<void> Function(AccountKeys keys) onComplete;
  final Random _random;
  final int confirmCount;

  RecoverySetupStep _step = RecoverySetupStep.explain;
  AccountKeys? _account;
  List<int> _positions = const [];
  bool _busy = false;
  bool _confirmWrong = false;
  String? _error;

  RecoverySetupStep get step => _step;
  bool get busy => _busy;

  /// The last confirmation was wrong. Says nothing about which word.
  bool get confirmWrong => _confirmWrong;

  /// Fixed copy for a failure, or null.
  String? get error => _error;

  /// The 12 words, only on the phrase step (and the confirm step, so the
  /// person can look again).
  List<String> get words =>
      (_step == RecoverySetupStep.phrase) ? _account!.phrase.words : const [];

  /// Which words the confirmation asks for, 0-based, ascending.
  List<int> get confirmPositions => _positions;

  /// Leaves the explanation: creates the keys and phrase, shows the phrase.
  Future<void> start() async {
    if (_busy || _step != RecoverySetupStep.explain) return;
    _busy = true;
    _error = null;
    notifyListeners();
    try {
      _account = await _keys.createAccountKeys(userId);
      final all = List<int>.generate(RecoveryPhrase.wordCount, (i) => i)
        ..shuffle(_random);
      _positions = (all.take(confirmCount).toList())..sort();
      _step = RecoverySetupStep.phrase;
    } on KeyManagementException catch (e) {
      _error = e.failure == KeyFailure.secureEnclaveUnavailable
          ? RecoveryCopy.setupUnavailable
          : RecoveryCopy.setupFailed;
    } catch (_) {
      _error = RecoveryCopy.setupFailed;
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  /// "I've written them down": on to the check. The phrase is hidden now.
  void continueToConfirm() {
    if (_step != RecoverySetupStep.phrase) return;
    _step = RecoverySetupStep.confirm;
    _confirmWrong = false;
    notifyListeners();
  }

  /// Back to the words from the confirmation.
  void showWordsAgain() {
    if (_step != RecoverySetupStep.confirm) return;
    _step = RecoverySetupStep.phrase;
    _confirmWrong = false;
    notifyListeners();
  }

  /// Checks the typed words ([answers] in the order of [confirmPositions]).
  /// Setup finishes only when every one matches. A wrong set is refused the
  /// same way whichever word is off, or if a word is missing.
  Future<bool> submitConfirmation(List<String> answers) async {
    if (_busy || _step != RecoverySetupStep.confirm) return false;
    final words = _account!.phrase.words;
    var ok = answers.length == _positions.length;
    // No early exit: every position is compared.
    for (var i = 0; i < _positions.length; i++) {
      final given = i < answers.length ? answers[i].trim().toLowerCase() : '';
      if (given != words[_positions[i]]) ok = false;
    }
    if (!ok) {
      _confirmWrong = true;
      notifyListeners();
      return false;
    }
    _busy = true;
    _confirmWrong = false;
    _error = null;
    notifyListeners();
    try {
      await onComplete(_account!);
      _account = null; // the phrase leaves memory with the controller
      _step = RecoverySetupStep.done;
      return true;
    } catch (_) {
      _error = RecoveryCopy.setupFailed;
      return false;
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _account = null;
    super.dispose();
  }
}
