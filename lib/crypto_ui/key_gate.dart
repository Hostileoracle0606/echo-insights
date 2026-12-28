import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../crypto/lumen_crypto.dart' show KeyFailure, KeyManagementException;
import '../providers/auth_provider.dart';
import '../providers/key_manager_provider.dart';
import '../providers/key_setup_provider.dart';
import '../providers/words_pending_provider.dart';
import '../services/key_setup_service.dart';
import 'recovery_copy.dart';
import 'recovery_entry_controller.dart';
import 'recovery_entry_screen.dart';

/// "Can't check your keys": shown when the key check could not be made
/// (offline, a phone not unlocked since restart). Nothing is recorded without a
/// key, so the conversation does not start; the next try asks again.
const keyCheckFailedMessage = "Can't check your keys, try again";

/// The status, asked again if the last ask failed. Null when it cannot be
/// made right now. A phone not yet unlocked since restart is waited for a
/// moment before giving up.
Future<KeyStatus?> _status(WidgetRef ref) async {
  for (var attempt = 0; attempt < 3; attempt++) {
    if (ref.read(keyStatusProvider).hasError) ref.invalidate(keyStatusProvider);
    try {
      return await ref.read(keyStatusProvider.future);
    } catch (error) {
      ref.invalidate(keyStatusProvider);
      final locked = error is KeyManagementException &&
          error.failure == KeyFailure.deviceLocked;
      if (!locked || attempt == 2) return null;
      await Future<void>.delayed(const Duration(milliseconds: 400));
    }
  }
  return null;
}

void _say(BuildContext context, String message) {
  if (!context.mounted) return;
  ScaffoldMessenger.maybeOf(context)
    ?..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));
}

/// What asking for the phrase came to.
enum RestoreOutcome {
  /// This phone already has the keys (or nobody is signed in): nothing to do.
  notNeeded,

  /// The phrase was entered and this phone is ready.
  restored,

  /// The user closed the phrase screen. Remembered for that notebook, so the
  /// screen is not opened again and again.
  cancelled,

  /// The key check could not be made (offline, a locked phone).
  checkFailed,

  /// Another ask is already open.
  busy,
}

/// Keeps one phrase screen open at a time and remembers who closed it, per
/// account and notebook, so a cancel is respected until the user moves to
/// another notebook.
class KeyRestoreGuard {
  bool inFlight = false;
  String? scope;
  final cancelled = <String>{};
}

final keyRestoreGuardProvider = Provider<KeyRestoreGuard>((ref) {
  ref.watch(authProvider.select((u) => u.valueOrNull?.id));
  return KeyRestoreGuard();
});

/// The phrase entry screen for a phone that has no key for this account.
/// True once this phone is restored. Says so when the check after it fails.
Future<bool> _restore(BuildContext context, WidgetRef ref) async {
  final user = ref.read(authProvider).valueOrNull;
  if (user == null || !context.mounted) return false;
  final controller = RecoveryEntryController(
    keyManager: ref.read(keyManagerProvider),
    userId: user.id,
    fetchBundle: ref.read(keySetupServiceProvider).fetchBundle,
  );
  final done = await Navigator.of(context).push<bool>(MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => RecoveryEntryScreen(controller: controller),
      )) ??
      false;
  controller.dispose();
  if (!done) return false;
  final after = await ref.read(keyStatusProvider.notifier).refresh();
  if (after == null && context.mounted) _say(context, keyCheckFailedMessage);
  return after == KeyStatus.ready;
}

/// On a new phone, opening the app or a notebook asks for the recovery phrase
/// at once instead of failing later with "check your connection".
///
/// [scope] names what asked (a notebook id, or `app`): a cancel is remembered
/// per account and scope, a change of scope asks afresh, and only one phrase
/// screen is ever open. [force] is for something the user just did on purpose
/// (Try again, Export): it ignores and clears a remembered cancel.
Future<RestoreOutcome> restoreIfNeeded(
  BuildContext context,
  WidgetRef ref, {
  String scope = 'app',
  bool force = false,
}) async {
  final user = ref.read(authProvider).valueOrNull;
  if (user == null) return RestoreOutcome.notNeeded;
  final guard = ref.read(keyRestoreGuardProvider);
  if (guard.inFlight) return RestoreOutcome.busy;
  if (guard.scope != scope) {
    // A different notebook: what was cancelled for the last one is forgotten.
    guard.scope = scope;
    guard.cancelled.clear();
  }
  if (force) guard.cancelled.remove('${user.id}/$scope');
  if (guard.cancelled.contains('${user.id}/$scope')) {
    return RestoreOutcome.cancelled;
  }
  guard.inFlight = true;
  try {
    final status = await _status(ref);
    if (status == null) return RestoreOutcome.checkFailed;
    if (status != KeyStatus.needsRestore) return RestoreOutcome.notNeeded;
    if (!context.mounted) return RestoreOutcome.cancelled;
    final restored = await _restore(context, ref);
    if (restored) {
      guard.cancelled.clear();
      return RestoreOutcome.restored;
    }
    guard.cancelled.add('${user.id}/$scope');
    return RestoreOutcome.cancelled;
  } finally {
    guard.inFlight = false;
  }
}

/// Asks for the phrase when a signed-in user's phone has no key (dashboard).
class KeyRestorePrompt extends ConsumerStatefulWidget {
  const KeyRestorePrompt({super.key});

  @override
  ConsumerState<KeyRestorePrompt> createState() => _KeyRestorePromptState();
}

class _KeyRestorePromptState extends ConsumerState<KeyRestorePrompt> {
  String? _asked;

  void _check() {
    final user = ref.read(authProvider).valueOrNull;
    if (user == null || _asked == user.id) return;
    _asked = user.id;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final outcome = await restoreIfNeeded(context, ref);
      // A check that could not be made is asked again later (the next sign-in
      // event or the next time this screen is shown), not given up on.
      if (outcome == RestoreOutcome.checkFailed ||
          outcome == RestoreOutcome.busy) {
        _asked = null;
      }
    });
  }

  @override
  void initState() {
    super.initState();
    _check();
  }

  @override
  Widget build(BuildContext context) {
    // A sign-in after the app started is asked too.
    ref.listen(authProvider, (_, __) => _check());
    return const SizedBox.shrink();
  }
}

/// Blocks a conversation until this phone holds the account's keys and the
/// account is flagged encrypted (MVP). True to go on.
///
/// - No keys anywhere: they are made and saved without a screen, and the
///   account is flagged. The twelve words must not stand before a first
///   conversation, so they are owed instead ([wordsPendingProvider]) and asked
///   for after it.
/// - A bundle on the server this phone cannot open (new phone, reinstall): the
///   phrase entry screen. LM-89: the phrase is how a new phone gets the key.
/// - Anything unknown (offline, phone still locked): false with
///   [keyCheckFailedMessage], so nothing is recorded without a key, and the
///   next try asks again.
Future<bool> ensureKeysReady(BuildContext context, WidgetRef ref) async {
  final status = await _status(ref);
  if (!context.mounted) return false;
  if (status == null) {
    _say(context, keyCheckFailedMessage);
    return false;
  }
  if (status == KeyStatus.ready) return true;
  if (!context.mounted) return false;
  if (status == KeyStatus.needsRestore) return _restore(context, ref);

  final user = ref.read(authProvider).valueOrNull;
  if (user == null) return false;
  final setup = ref.read(keySetupServiceProvider);
  final keys = ref.read(keyManagerProvider);
  final keyStatus = ref.read(keyStatusProvider.notifier);
  try {
    await ref.read(wordsPendingProvider.notifier).owed(user.id);
    await setup.upload(await keys.createAccountKeys(user.id));
  } catch (error) {
    if (context.mounted) {
      _say(
          context,
          error is KeyManagementException &&
                  error.failure == KeyFailure.secureEnclaveUnavailable
              ? RecoveryCopy.setupUnavailable
              : RecoveryCopy.setupFailed);
    }
    return false;
  }
  final after = await keyStatus.refresh();
  if (after == null && context.mounted) _say(context, keyCheckFailedMessage);
  return after == KeyStatus.ready;
}
