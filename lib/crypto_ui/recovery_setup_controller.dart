import 'dart:math';

import 'package:flutter/foundation.dart';

import '../crypto/lumen_crypto.dart';
import 'recovery_copy.dart';

enum RecoverySetupStep { explain, phrase, confirm, done }

/// Writing the words down (LM-91): explanation, the phrase of the key this
/// phone already holds, then a confirmation that must pass before
/// [onComplete] runs. No widgets here.
///
/// The phrase lives in this object only between [start] and completion; it is
/// never written, logged or copied. Nothing here prints.
class RecoverySetupController extends ChangeNotifier {
  RecoverySetupController({
    required KeyManager keyManager,
    required this.reauth,
    required this.onComplete,
    Random? random,
    this.confirmCount = 3,
  })  : _keys = keyManager,
        _random = random ?? Random.secure();

  final KeyManager _keys;

  /// Asks for Face ID or the passcode again (LM-47's re-auth); true on pass.
  final Future<bool> Function(String reason) reauth;

  /// Called once, after the confirmation is right.
  final Future<void> Function() onComplete;
  final Random _random;
  final int confirmCount;

  RecoverySetupStep _step = RecoverySetupStep.explain;
  List<String> _words = const [];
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
      _step == RecoverySetupStep.phrase ? _words : const [];

  /// Which words the confirmation asks for, 0-based, ascending.
  List<int> get confirmPositions => _positions;

  /// Leaves the explanation: shows the phrase, once [reauth] passes.
  Future<void> start() async {
    if (_busy || _step != RecoverySetupStep.explain) return;
    _busy = true;
    _error = null;
    notifyListeners();
    try {
      if (!await reauth(RecoveryCopy.showReauthReason)) {
        _error = RecoveryCopy.showDenied;
        return;
      }
      _words = (await _keys.recoveryPhrase()).words;
      final all = List<int>.generate(RecoveryPhrase.wordCount, (i) => i)
        ..shuffle(_random);
      _positions = (all.take(confirmCount).toList())..sort();
      _step = RecoverySetupStep.phrase;
    } catch (_) {
      _error = RecoveryCopy.showFailed;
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
    var ok = answers.length == _positions.length;
    // No early exit: every position is compared.
    for (var i = 0; i < _positions.length; i++) {
      final given = i < answers.length ? answers[i].trim().toLowerCase() : '';
      if (given != _words[_positions[i]]) ok = false;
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
      await onComplete();
      _words = const []; // the phrase leaves memory with the controller
      _step = RecoverySetupStep.done;
      return true;
    } catch (_) {
      _error = RecoveryCopy.confirmFailed;
      return false;
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _words = const [];
    super.dispose();
  }
}
