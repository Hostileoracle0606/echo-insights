import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../audio/voice_engine.dart' show MicPermission;
import '../../crypto_ui/key_gate.dart';
import '../../providers/privacy_screen_provider.dart';
import '../privacy/who_hears_you_screen.dart';
import 'microphone_screen.dart';

/// One run at a time, whoever asks.
class _Guard {
  bool busy = false;
}

final _guardProvider = Provider<_Guard>((_) => _Guard());

/// The one way to a conversation: "Who hears you", then this account's keys,
/// then the microphone, each skipping itself once done. True when everything
/// is in place; false when the person stopped, a check failed, or another call
/// is already at it. A caller checks it is still mounted before starting.
///
/// The steps run in an overlay entry of their own, so they carry on if the
/// widget that asked is gone, and end (false) if the navigator goes.
Future<bool> prepareForConversation(BuildContext context, WidgetRef ref) async {
  if (!context.mounted) return false;
  final guard = ref.read(_guardProvider);
  if (guard.busy) return false;
  final overlay = Overlay.of(context, rootOverlay: true);
  final done = Completer<bool>();
  // maintainState: a screen laid over it must not end the run.
  final entry = OverlayEntry(
    maintainState: true,
    builder: (_) => _Steps(done: done),
  );
  guard.busy = true;
  try {
    overlay.insert(entry);
    // The overlay itself may go in the very frame that would have built the
    // entry: then nothing would ever answer.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!entry.mounted && !done.isCompleted) done.complete(false);
    });
    return await done.future;
  } finally {
    entry
      ..remove()
      ..dispose();
    guard.busy = false;
  }
}

/// Draws nothing: it lends the steps a context and a ref that outlast the
/// caller's.
class _Steps extends ConsumerStatefulWidget {
  const _Steps({required this.done});

  final Completer<bool> done;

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
    if (!widget.done.isCompleted) widget.done.complete(false);
    super.dispose();
  }

  Future<void> _run() async {
    if (!mounted) return;
    final done = widget.done;
    try {
      final ready = await _ready();
      if (!done.isCompleted) done.complete(ready);
    } catch (error, stack) {
      if (!done.isCompleted) done.completeError(error, stack);
    }
  }

  Future<bool> _ready() async {
    // Once per account. Nothing is shown (and nothing waits) once it has been
    // seen, or when the profile read failed: privacy copy never blocks the mic.
    if (await shouldShowPrivacyScreen(ref)) {
      if (!mounted) return false;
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
    if (!mounted || !await ensureKeysReady(context, ref)) return false;
    if (!mounted) return false;
    final permission = await ref.read(micPermissionProvider)();
    if (!mounted) return false;
    if (permission == MicPermission.granted) return true;
    final allowed = await Navigator.of(context).push<bool>(MaterialPageRoute(
      fullscreenDialog: true,
      builder: (_) =>
          MicrophoneScreen(refused: permission == MicPermission.refused),
    ));
    return allowed ?? false;
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
