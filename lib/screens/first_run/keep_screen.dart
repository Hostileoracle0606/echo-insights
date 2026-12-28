import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../crypto_ui/key_gate.dart';
import '../../first_run/first_run.dart';
import '../../providers/journal_provider.dart' show pickUpThreadProvider;
import '../../providers/key_setup_provider.dart';
import '../../providers/privacy_screen_provider.dart';
import '../../services/key_setup_service.dart' show KeyStatus;
import '../../widgets/lumen_ui.dart';

/// Signed in with a first conversation still in hand: makes this account's
/// keys if it has none, saves the conversation under them, and goes back into it.
class KeepScreen extends ConsumerStatefulWidget {
  const KeepScreen({super.key});

  @override
  ConsumerState<KeepScreen> createState() => _KeepScreenState();
}

class _KeepScreenState extends ConsumerState<KeepScreen> {
  bool _working = true;

  /// An older account on a new phone, whose words were not entered.
  bool _needsWords = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_keep()));
  }

  Future<void> _keep() async {
    if (!mounted) return;
    setState(() => _working = true);
    final run = ref.read(firstRunProvider);
    if (run.turns.isEmpty) return context.go('/dashboard');
    // They read Who hears you before the first word.
    unawaited(ref.read(privacyScreenSeenProvider.notifier).markSeen());
    final ready = await ensureKeysReady(context, ref);
    if (!mounted) return;
    if (!ready) {
      return setState(() {
        _working = false;
        _needsWords =
            ref.read(keyStatusProvider).valueOrNull == KeyStatus.needsRestore;
      });
    }
    try {
      final id = await ref.read(firstConversationSaverProvider).save(run);
      if (!mounted) return;
      run.clear();
      ref.read(pickUpThreadProvider.notifier).state = id;
      context.go('/notebook/$id?start=true');
    } catch (error) {
      debugPrint('First conversation not saved: ${error.runtimeType}');
      if (mounted) {
        setState(() {
          _working = false;
          _needsWords = false;
        });
      }
    }
  }

  void _letGo() {
    ref.read(firstRunProvider).clear();
    context.go('/dashboard');
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        body: LumenPage(
          safeTop: MediaQuery.paddingOf(context).top,
          top: const [],
          middle: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Semantics(
                  header: true,
                  liveRegion: true,
                  child: Text(
                    _working
                        ? 'Keeping your conversation.'
                        : _needsWords
                            ? 'Your twelve words come first.'
                            : "That didn't save.",
                    style: lumenTitle(context),
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  _working
                      ? 'This takes a moment.'
                      : _needsWords
                          ? 'This phone needs them to open your journal and '
                              'keep this conversation in it.'
                          : 'Your conversation is still here. Please check '
                              'your connection and try again.',
                  style: lumenText(context, size: 17),
                ),
              ],
            ),
          ),
          bottom: _working
              ? const []
              : [
                  LumenButton(
                    key: const Key('keepAgain'),
                    label: _needsWords ? 'Enter my words' : 'Try again',
                    onPressed: _keep,
                  ),
                  const SizedBox(height: 6),
                  LumenLink(
                    key: const Key('letGo'),
                    label: 'Let this conversation go',
                    onPressed: _letGo,
                  ),
                ],
        ),
      );
}
