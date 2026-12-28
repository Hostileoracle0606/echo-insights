import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../audio/voice_engine.dart' show MicPermission;
import '../../crypto/lumen_crypto.dart' show KeyFailure, KeyManagementException;
import '../../crypto_ui/key_gate.dart';
import '../../env.dart';
import '../../first_run/billing.dart';
import '../../providers/auth_provider.dart';
import '../../providers/key_setup_provider.dart';
import '../../providers/privacy_screen_provider.dart';
import '../../security/app_lock.dart' show AppLockStatus;
import '../../security/app_lock_provider.dart';
import '../../services/key_setup_service.dart' show KeyStatus;
import '../privacy/who_hears_you_screen.dart';
import '../first_run/paywall_screen.dart';
import 'microphone_screen.dart';

/// One run's answer, and whether anyone still wants it.
class _Run {
  _Run(this._stillWanted);

  final bool Function() _stillWanted;
  final done = Completer<bool>();

  /// False for good once it has an answer; until then, false once the account
  /// has changed or the person has gone on.
  bool get wanted => !done.isCompleted && _stillWanted();

  void end(bool ready) {
    if (!done.isCompleted) done.complete(ready);
  }
}

/// One run at a time, whoever asks.
class _Guard {
  _Run? run;
}

final _guardProvider = Provider<_Guard>((_) => _Guard());

/// The one way to a conversation: "Who hears you", then this account's keys,
/// then the microphone (or the choice to type), each skipping itself once done. True when everything
/// is in place; false when the person stopped, a check failed, nobody is
/// signed in, the account changed on the way, or another call is already at
/// it. A caller checks it is still mounted before starting. It begins only
/// once the app lock is open and its shield down, and waits for that again
/// before it answers true.
///
/// [stillWanted] turns false once the person has gone to another screen: the
/// run then shows and records nothing more, ends false, and does not stand in
/// the way of the next call. Without it the run carries on.
///
/// [onBackToHome] takes the caller home, for the microphone screen's Back to
/// home; a caller that is already there gives none.
///
/// The steps run in an overlay entry of their own, so they carry on if the
/// widget that asked is gone, and end (false) if the navigator goes.
Future<bool> prepareForConversation(BuildContext context, WidgetRef ref,
    {bool Function()? stillWanted,
    Future<void> Function()? onBackToHome}) async {
  if (!context.mounted) return false;
  final container = ProviderScope.containerOf(context, listen: false);
  String? signedIn() => container.read(authProvider).valueOrNull?.id;
  final account = signedIn();
  if (account == null) return false;
  final run =
      _Run(() => signedIn() == account && (stillWanted?.call() ?? true));
  if (!run.wanted) return false;
  final guard = ref.read(_guardProvider);
  final held = guard.run;
  if (held != null) {
    if (held.wanted) return false;
    // Nobody wants it, and it is only waiting on something: it is over.
    held.end(false);
  }
  final overlay = Overlay.of(context, rootOverlay: true);
  // maintainState: a screen laid over it must not end the run.
  final entry = OverlayEntry(
    maintainState: true,
    builder: (_) => _Steps(run: run, onBackToHome: onBackToHome),
  );
  guard.run = run;
  try {
    overlay.insert(entry);
    // The overlay itself may go in the very frame that would have built the
    // entry: then nothing would ever answer.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!entry.mounted) run.end(false);
    });
    return await run.done.future;
  } finally {
    entry
      ..remove()
      ..dispose();
    if (guard.run == run) guard.run = null;
  }
}

/// Draws nothing: it lends the steps a context and a ref that outlast the
/// caller's.
class _Steps extends ConsumerStatefulWidget {
  const _Steps({required this.run, required this.onBackToHome});

  final _Run run;
  final Future<void> Function()? onBackToHome;

  @override
  ConsumerState<_Steps> createState() => _StepsState();
}

class _StepsState extends ConsumerState<_Steps> {
  @override
  void initState() {
    super.initState();
    // A route cannot be pushed while this is being built.
    WidgetsBinding.instance.addPostFrameCallback((_) => _run());
  }

  @override
  void dispose() {
    // A screen that goes with its navigator never answers.
    widget.run.end(false);
    super.dispose();
  }

  /// Asked, with [mounted], after every wait and before anything is shown.
  bool get _dropped => !widget.run.wanted;

  Future<void> _run() async {
    if (!mounted) return;
    final run = widget.run;
    try {
      run.end(await _ready());
    } catch (error, stack) {
      if (!run.done.isCompleted) run.done.completeError(error, stack);
    }
  }

  Future<bool> _ready() async {
    if (!mounted || _dropped) return false;
    // Home asks by itself at launch, maybe behind the lock, where nothing may
    // be shown or recorded as seen.
    await _lockLifted();
    if (!mounted || _dropped) return false;
    if (!await _hasPlan()) return false;
    if (!mounted || _dropped) return false;
    // Once per account. Nothing is shown (and nothing waits) once it has been
    // seen, or when the profile read failed: privacy copy never blocks the mic.
    if (await shouldShowPrivacyScreen(ref)) {
      if (!mounted || _dropped) return false;
      // The read can take a moment, long enough for the app to be left.
      await _lockLifted();
      if (!mounted || _dropped) return false;
      // Recorded as soon as it is shown, so closing it still counts as seen.
      unawaited(ref.read(privacyScreenSeenProvider.notifier).markSeen());
      if (!await showWhoHearsYou(context,
          firstTime: true, continueLabel: 'Got it')) {
        return false;
      }
    }
    // MVP: no conversation (mic, Talk, Type, Lumen opening a notebook) until
    // this phone holds the account's keys. A failed check stops it: nothing
    // may be recorded without a key.
    if (!mounted || _dropped || !await _keys()) return false;
    if (!mounted || _dropped) return false;
    final permission = await ref.read(micPermissionProvider)();
    if (!mounted || _dropped) return false;
    if (permission != MicPermission.granted && !ref.read(typeInsteadProvider)) {
      final allowed = await Navigator.of(context).push<bool>(MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => MicrophoneScreen(
          refused: permission == MicPermission.refused,
          onBackToHome: widget.onBackToHome,
        ),
      ));
      if (allowed != true || !mounted) return false;
    }
    // The lock or its shield may have closed during any of the waits above.
    await _lockLifted();
    return mounted && !_dropped;
  }

  /// True at once unless the build sells plans and this account has none.
  Future<bool> _hasPlan() async {
    if (!Env.billingEnabled) return true;
    // Asked again after a no: they may have paid since.
    if (ref.read(mayTalkProvider).valueOrNull == false) {
      ref.invalidate(mayTalkProvider);
    }
    if (await ref.read(mayTalkProvider.future)) return true;
    if (!mounted || _dropped) return false;
    await _lockLifted();
    if (!mounted || _dropped) return false;
    return await Navigator.of(context).push<bool>(MaterialPageRoute(
          fullscreenDialog: true,
          builder: (_) => const PaywallScreen(forAccount: true),
        )) ??
        false;
  }

  /// Done once the app lock is open and its shield down, at once if so already.
  /// With the app lock on, that also means the app is in front; with it off
  /// there is no shield, and nothing to wait for.
  Future<void> _lockLifted() async {
    final lifted = Completer<void>();
    final watch = ref.listenManual(
      appLockProvider.select(
          (lock) => lock.status == AppLockStatus.unlocked && !lock.shielded),
      (_, open) {
        if (open && !lifted.isCompleted) lifted.complete();
      },
      fireImmediately: true,
    );
    await lifted.future;
    watch.close();
  }

  /// [ensureKeysReady], showing nothing once the run is not wanted. The gate
  /// puts up its screen, or its message, as soon as it has the key status, so
  /// that is asked for here first, where the run can still be dropped.
  Future<bool> _keys() async {
    final status = await _askKeyStatus();
    if (!mounted || _dropped) return false;
    if (status == null) {
      ScaffoldMessenger.maybeOf(context)
        ?..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text(keyCheckFailedMessage)));
      return false;
    }
    final ready = await ensureKeysReady(context, ref);
    if (!mounted) return false;
    if (!_dropped) return ready;
    // The check it makes after a setup or a restore says so when it fails, and
    // by then that may be over another screen.
    if (!ready) ScaffoldMessenger.maybeOf(context)?.clearSnackBars();
    return false;
  }

  /// Asks as the gate does (key_gate.dart): again for a phone not yet unlocked
  /// since restart. Null when it cannot be made, or nobody is waiting.
  Future<KeyStatus?> _askKeyStatus() async {
    for (var attempt = 0; attempt < 3 && mounted && !_dropped; attempt++) {
      if (ref.read(keyStatusProvider).hasError) {
        ref.invalidate(keyStatusProvider);
      }
      try {
        return await ref.read(keyStatusProvider.future);
      } catch (error) {
        if (!mounted || _dropped) return null;
        ref.invalidate(keyStatusProvider);
        final locked = error is KeyManagementException &&
            error.failure == KeyFailure.deviceLocked;
        if (!locked || attempt == 2) return null;
        await Future<void>.delayed(const Duration(milliseconds: 400));
      }
    }
    return null;
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
