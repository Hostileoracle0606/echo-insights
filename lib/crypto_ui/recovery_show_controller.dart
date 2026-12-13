import 'package:flutter/foundation.dart';

import '../crypto/lumen_crypto.dart';
import 'recovery_copy.dart';

/// "Show my recovery phrase", later (LM-91): the words come out only after
/// re-authentication, and go away again on [hide] or when the app leaves the
/// foreground.
class RecoveryShowController extends ChangeNotifier {
  RecoveryShowController({
    required KeyManager keyManager,
    required this.reauth,
  }) : _keys = keyManager;

  final KeyManager _keys;

  /// Asks for Face ID or the passcode again (LM-47's re-auth); true on pass.
  final Future<bool> Function(String reason) reauth;

  List<String> _words = const [];
  bool _busy = false;
  String? _error;

  bool get busy => _busy;
  bool get revealed => _words.isNotEmpty;
  String? get error => _error;

  /// Empty until [reveal] passes.
  List<String> get words => _words;

  Future<void> reveal() async {
    if (_busy || revealed) return;
    _busy = true;
    _error = null;
    notifyListeners();
    try {
      if (!await reauth(RecoveryCopy.showReauthReason)) {
        _error = RecoveryCopy.showDenied;
        return;
      }
      final phrase = await _keys.recoveryPhrase();
      _words = phrase.words;
    } catch (_) {
      _error = RecoveryCopy.showFailed;
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  void hide() {
    if (_words.isEmpty) return;
    _words = const [];
    notifyListeners();
  }

  @override
  void dispose() {
    _words = const [];
    super.dispose();
  }
}
