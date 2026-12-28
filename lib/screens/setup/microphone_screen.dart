import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../audio/voice_engine.dart';
import '../../security/app_lock.dart' show AppLockStatus;
import '../../security/app_lock_provider.dart';
import '../../widgets/lumen_ui.dart';

/// What iOS holds about the microphone; a provider so a test can answer.
final micPermissionProvider = Provider<Future<MicPermission> Function()>(
    (_) => VoiceEngine.instance.micPermission);

/// Opens Lumen's page in iOS Settings; a provider so a test can answer.
final openSettingsProvider = Provider<Future<bool> Function()>(
    (_) => () => launchUrl(Uri.parse('app-settings:')));

/// Someone chose to type: until Lumen is opened again, conversations start
/// without asking for the microphone. Tapping it asks again.
final typeInsteadProvider = StateProvider<bool>((_) => false);

/// Says what the microphone is for before iOS asks, or, once [refused], where
/// to turn it on. Pops with true when a conversation may start: with the
/// microphone, or typed ([typeInsteadProvider]).
class MicrophoneScreen extends ConsumerStatefulWidget {
  const MicrophoneScreen({super.key, required this.refused, this.onBackToHome});

  final bool refused;

  /// Run by Back to home once this screen has closed.
  final Future<void> Function()? onBackToHome;

  @override
  ConsumerState<MicrophoneScreen> createState() => _MicrophoneScreenState();
}

class _MicrophoneScreenState extends ConsumerState<MicrophoneScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final AnimationController _enter =
      AnimationController(vsync: this, duration: Entrance.duration);
  late bool _refused = widget.refused;
  bool _asking = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _enter.value = 1;
    } else if (_enter.isDismissed) {
      _enter.forward();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _enter.dispose();
    super.dispose();
  }

  // Back from iOS Settings: carry on if it was allowed there.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_lookAgain());
  }

  Future<void> _lookAgain() async {
    final permission = await ref.read(micPermissionProvider)();
    if (permission == MicPermission.granted) _close(true);
  }

  Future<void> _turnOn() async {
    if (_asking) return;
    setState(() => _asking = true);
    bool allowed;
    try {
      allowed = await VoiceEngine.instance.requestMicPermission();
    } catch (_) {
      // No answer to be had here: the conversation looks for itself as it
      // starts, and is typed if there is no microphone.
      allowed = true;
    }
    if (!mounted) return;
    setState(() {
      _asking = false;
      _refused = !allowed;
    });
    if (allowed) _close(true);
  }

  /// Once only: a popped route is no longer the current one.
  bool get _current => mounted && (ModalRoute.of(context)?.isCurrent ?? false);

  void _close(bool allowed) {
    if (!_current) return;
    // No conversation starts behind the app lock; lifting it looks again.
    if (allowed && ref.read(appLockProvider).status != AppLockStatus.unlocked) {
      return;
    }
    Navigator.of(context).pop(allowed);
  }

  void _type() {
    if (!_current) return;
    ref.read(typeInsteadProvider.notifier).state = true;
    _close(true);
  }

  // Closed before the caller leaves: a notebook still opening waits on this
  // screen, and leaving it waits on the opening.
  Future<void> _home() async {
    if (!_current) return;
    _close(false);
    await widget.onBackToHome?.call();
  }

  Widget get _typeInstead => LumenButton(
        key: const Key('typeInstead'),
        label: 'Type instead',
        kind: LumenButtonKind.light,
        onPressed: _type,
      );

  @override
  Widget build(BuildContext context) {
    ref.listen(appLockProvider.select((lock) => lock.status), (_, status) {
      if (status == AppLockStatus.unlocked) unawaited(_lookAgain());
    });
    final short = isShortPhone(context);
    final plainText = MediaQuery.textScalerOf(context).scale(10) <= 10;
    return Scaffold(
      body: Entrance(
        entrance: _enter,
        child: LumenPage(
          safeTop: MediaQuery.paddingOf(context).top,
          top: const [],
          middle: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                LumenMic(size: short ? 84 : 104, halo: 12, off: _refused),
                const SizedBox(height: 44),
                Rise(
                  child: Semantics(
                    header: true,
                    child: Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Text(
                        plainText
                            ? 'Lumen listens\nwhen the light is on.'
                            : 'Lumen listens when the light is on.',
                        textAlign: TextAlign.center,
                        style: lumenTitle(context),
                      ),
                    ),
                  ),
                ),
                Rise(
                  order: 1,
                  child: Semantics(
                    liveRegion: _refused,
                    child: Text(
                      _refused
                          ? 'The microphone is off for Lumen. You can turn it '
                              'on in Settings, or type instead.'
                          : 'Only during a conversation, and you can pause '
                              'the microphone at any time.',
                      textAlign: TextAlign.center,
                      style: lumenText(context, size: short ? 14 : 15),
                    ),
                  ),
                ),
              ],
            ),
          ),
          bottom: _refused
              ? [
                  Rise(
                    order: 2,
                    child: LumenButton(
                      label: 'Open Settings',
                      onPressed: () => ref.read(openSettingsProvider)(),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Rise(order: 3, child: _typeInstead),
                  const SizedBox(height: 6),
                  Rise(
                    order: 4,
                    child: LumenLink(label: 'Back to home', onPressed: _home),
                  ),
                ]
              : [
                  Rise(
                    order: 2,
                    child: LumenButton(
                      label: 'Turn on the microphone',
                      busy: _asking,
                      onPressed: _turnOn,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Rise(order: 3, child: _typeInstead),
                  const SizedBox(height: 6),
                  Rise(
                    order: 4,
                    child: LumenLink(
                        label: 'Not now', onPressed: () => _close(false)),
                  ),
                ],
        ),
      ),
    );
  }
}
