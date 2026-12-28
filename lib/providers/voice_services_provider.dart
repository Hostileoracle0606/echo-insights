import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../audio/audio_output.dart';
import '../services/user_graph_service.dart';
import '../security/app_lock.dart' show AppLockStatus;
import '../security/app_lock_provider.dart';
import '../services/live_credentials.dart';
import '../services/mem0_memory_service.dart' show mem0RecallEnabled;
import 'auth_provider.dart';
import 'catch_up_provider.dart';
import 'journal_provider.dart'
    show forgottenThisRunProvider, journalProvider, turnJournalServiceProvider;
import 'forget_redactor_provider.dart';
import 'forget_sync_provider.dart';
import 'transcript_erase_provider.dart';
import 'opening_prep_provider.dart';
import 'pseudonym_provider.dart';
import 'shared_log_provider.dart';
import 'supabase_provider.dart';
import 'words_pending_provider.dart';

/// App-level voice services: they live for the signed-in user, not for a
/// notebook (plan: Phase 1). [VoiceServicesBinding] starts and stops them.
final liveCredentialsProvider = Provider<LiveCredentials>((ref) {
  final runtime = ref.watch(notebookRuntimeServiceProvider);
  final credentials = LiveCredentials(fetch: runtime.startUserLiveSession);
  ref.onDispose(credentials.stop);
  return credentials;
});

final audioOutputProvider = Provider<AudioOutput>((ref) {
  // The player's backend prepares the native engine (session included).
  final output = AudioOutput();
  ref.onDispose(output.stop);
  return output;
});

/// Clears account data from memory and waits for the persistent wipes.
final accountLocalCleanupProvider = Provider<Future<void> Function()>((ref) {
  return () async {
    ref.read(catchUpProvider.notifier).signedOut();
    if (mem0RecallEnabled) ref.read(mem0RebuildRunnerProvider).stop();
    ref.read(openingPrepProvider).clear();
    ref.read(forgottenThisRunProvider).clear();
    ref.read(earlierMemoryCacheProvider).clear();
    await Future.wait<void>([
      Future.sync(
          () => ref.read(forgetRedactorProvider).clear(requireDiskWipe: true)),
      Future.sync(() =>
          ref.read(pseudonymServiceProvider).clear(requireDiskWipe: true)),
      Future.sync(() => ref.read(sharedLogProvider).clearAll()),
    ]);
  };
});

/// Deletion also erases pending speech checkpoints from this phone.
final deletedAccountCleanupProvider = Provider<Future<void> Function()>((ref) {
  final cleanup = ref.watch(accountLocalCleanupProvider);
  return () async {
    await Future.wait<void>([
      cleanup(),
      Future.sync(() => ref.read(turnJournalServiceProvider).forgetAll()),
      // Forgets that had not finished hold names: they go with the account.
      Future.sync(() => ref.read(unfinishedForgetsProvider).clearAll()),
      Future.sync(() => ref.read(wordsPendingStoreProvider).clearAll()),
    ]);
  };
});

/// Drops the local state for an ordinary sign-out or account switch.
final signedOutCleanupProvider = Provider<void Function()>((ref) {
  final cleanup = ref.watch(accountLocalCleanupProvider);
  // Auth can emit signedOut during deletion recovery. Only the deletion flow
  // may clear its marker, after including the phone's durable turn journal.
  return () => unawaited(cleanup().catchError((Object error) {
        debugPrint('Local sign-out cleanup failed: ${error.runtimeType}');
      }));
});

class VoiceServicesBinding {
  VoiceServicesBinding({
    required this.credentials,
    required this.audioOutput,
    this.runtimeConfigured = true,
    this.warmUp,
    this.onResume,
    this.onSignedOut,
    this.onBackground,
  });

  final LiveCredentials credentials;
  final AudioOutput audioOutput;

  /// Readies what the first notebook open reads, so it isn't paid between
  /// tapping New notebook and Lumen's greeting.
  final Future<void> Function()? warmUp;

  /// Runs when the app returns to the foreground (signed in): refreshes the
  /// session brief.
  final Future<void> Function()? onResume;

  /// Runs when the app leaves the foreground (signed in): a held brief is
  /// distrusted until the forget check after the next resume succeeds.
  final void Function()? onBackground;

  /// Runs on sign-out: drops per-account state held for the opening.
  final void Function()? onSignedOut;

  /// Without a runtime URL there is nothing to fetch tokens from.
  final bool runtimeConfigured;
  bool _signedIn = false;
  String? _userId;

  /// [userId] lets a change of account with no signed-out event between (a
  /// token swap, a second sign-in) clean up like a sign-out: otherwise the
  /// next account would inherit the last one's names, brief and shared log.
  void signedInChanged(bool signedIn, {String? userId}) {
    if (signedIn &&
        _signedIn &&
        userId != null &&
        _userId != null &&
        userId != _userId) {
      signedInChanged(false);
    }
    if (signedIn) _userId = userId ?? _userId;
    if (!signedIn) _userId = null;
    if (signedIn == _signedIn) return;
    _signedIn = signedIn;
    if (signedIn) {
      if (runtimeConfigured) credentials.start();
      audioOutput.start();
      warmUp?.call();
    } else {
      credentials.stop();
      audioOutput.stop();
      onSignedOut?.call();
    }
  }

  void lifecycleChanged(AppLifecycleState lifecycle) {
    if (!_signedIn) return;
    switch (lifecycle) {
      case AppLifecycleState.resumed:
        credentials.resume();
        // A start that failed earlier (or never ran) gets another chance.
        audioOutput.start();
        onResume?.call();
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
        onBackground?.call();
        credentials.pause();
      case AppLifecycleState.inactive:
      case AppLifecycleState.detached:
        break;
    }
  }
}

/// Wraps the app so the voice services follow auth state and lifecycle.
class VoiceServicesScope extends ConsumerStatefulWidget {
  const VoiceServicesScope({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<VoiceServicesScope> createState() => _VoiceServicesScopeState();
}

class _VoiceServicesScopeState extends ConsumerState<VoiceServicesScope>
    with WidgetsBindingObserver {
  // Built on the first sign-in: the services need a configured Supabase
  // client, which a signed-out (or unconfigured) app may not have.
  VoiceServicesBinding? _binding;

  void _signedInChanged(bool signedIn, [String? userId]) {
    if (!signedIn && _binding == null) return;
    if (_binding == null) {
      final journal = ref.read(turnJournalServiceProvider);
      final openingPrep = ref.read(openingPrepProvider);
      final sharedLog = ref.read(sharedLogProvider);
      final forgotten = ref.read(forgetRedactorProvider);
      _binding = VoiceServicesBinding(
        credentials: ref.read(liveCredentialsProvider),
        audioOutput: ref.read(audioOutputProvider),
        runtimeConfigured:
            ref.read(notebookRuntimeServiceProvider).isConfigured,
        // Both are best-effort and independent; neither blocks a session.
        warmUp: () {
          // Signed in again: "What Lumen shared" records once more (LM-57).
          return Future.wait([
            sharedLog.resume(),
            journal.warmUp(),
            openingPrep.refresh(),
            // Who this account forgot, before anything is sent (LM-63).
            forgotten.ensureLoaded(),
            // A forget made on another phone (I2).
            runForgetCheck(() => ref.read(forgetSyncProvider)),
          ]).whenComplete(() {
            // An erase cut short last time carries on (R35), in the
            // background: it never holds up a session.
            unawaited(runEraseResume(
                () => ref.read(transcriptEraseProvider.notifier)));
            // A Forget that could not finish (offline, killed, timed out) is
            // finished now.
            unawaited(_resumeForgets());
            // LM-103: finish what an earlier run left (turns, cards, the
            // brief), in the background once the app lock is open. After
            // the forget check, so nothing goes out with a forgotten name.
            _requestCatchUp();
          });
        },
        // Coming back also re-asks for a brief that failed earlier.
        onResume: () => Future.wait([
          runForgetCheck(() => ref.read(forgetSyncProvider)),
          // Unawaited inside: an erase may take a while.
          Future.sync(() => unawaited(runEraseResume(
              () => ref.read(transcriptEraseProvider.notifier)))),
          Future.sync(() => unawaited(_resumeForgets())),
          openingPrep.refresh(),
          openingPrep.retryPendingBrief(),
        ]).whenComplete(_requestCatchUp),
        onSignedOut: ref.read(signedOutCleanupProvider),
        // Fails closed: until a check after the next resume succeeds, the
        // held brief (it may name someone forgotten elsewhere) isn't played.
        onBackground: () => openingPrep.setForgetCheckOk(false),
      );
    }
    _binding!.signedInChanged(signedIn, userId: userId);
  }

  /// Finishes Forgets that could not finish before. Never fails a launch.
  Future<void> _resumeForgets() async {
    try {
      await ref.read(journalProvider.notifier).resumeUnfinishedForgets();
    } catch (error) {
      debugPrint('Unfinished forgets not resumed: ${error.runtimeType}');
    }
  }

  /// Catch-up never fails a launch or a resume.
  void _requestCatchUp() {
    if (!mounted) return;
    // A sign-out may have landed while the warm-up or resume work ran.
    if (ref.read(authProvider).valueOrNull == null) return;
    try {
      ref.read(catchUpProvider.notifier).request();
      // Behind MEM0_RECALL_ENABLED: a no-op with the flag off.
      if (mem0RecallEnabled) ref.read(mem0RebuildRunnerProvider).request();
    } catch (error) {
      debugPrint('Catch-up not started: ${error.runtimeType}');
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Catch-up runs only while the app lock is open (it waits for the
    // unlock, and locking stops it). AppLockGate sees the lifecycle first, so
    // a resume past the grace period is already locked when onResume asks.
    ref.listenManual<AppLockStatus>(
      appLockProvider.select((lock) => lock.status),
      (_, status) => ref
          .read(catchUpProvider.notifier)
          .setUnlocked(status == AppLockStatus.unlocked),
      fireImmediately: true,
    );
    final user = ref.read(authProvider).valueOrNull;
    _signedInChanged(user != null, user?.id);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState lifecycle) {
    _binding?.lifecycleChanged(lifecycle);
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(authProvider, (_, next) {
      _signedInChanged(next.valueOrNull != null, next.valueOrNull?.id);
    });
    // Any touch means someone is here: keep the held token fresh (refreshes
    // stop after a stretch without activity).
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) => _binding?.credentials.noteActivity(),
      child: widget.child,
    );
  }
}
