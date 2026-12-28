import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kReleaseMode;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../audio/clip_player.dart';
import '../../audio/voice_engine.dart';
import '../../privacy/draft_copy.dart' show ownerApprovedPrivacyCopy;
import '../../services/intro_seen_store.dart';
import '../../widgets/lumen_ui.dart';
import '../privacy/who_hears_you_screen.dart';
import '../setup/microphone_screen.dart'
    show micPermissionProvider, openSettingsProvider;
import 'film/film_controller.dart';
import 'film/film_ends.dart';
import 'film/film_panes.dart';
import 'film/film_parts.dart';
import 'kept_private_screen.dart';

/// Asks iOS for the microphone; a provider so a test can answer.
final askForMicProvider = Provider<Future<bool> Function()>(
    (_) => VoiceEngine.instance.requestMicPermission);

/// The first-run introduction: one film that Lumen narrates and a thumb can
/// move, ending where the first conversation begins. Nothing here records or
/// touches the network.
class WelcomeScreen extends ConsumerStatefulWidget {
  const WelcomeScreen({super.key});

  @override
  ConsumerState<WelcomeScreen> createState() => _WelcomeScreenState();
}

class _WelcomeScreenState extends ConsumerState<WelcomeScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final ClipPlayer _clip = ref.read(clipPlayerProvider);
  late final FilmController _film = FilmController(vsync: this, clip: _clip);
  final _spots = Spots();
  final _stage = GlobalKey();
  late final bool _returning = ref.read(introSeenProvider).onlyIntroduction;
  bool _refused = false;
  bool _busy = false;
  bool _dragging = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // They have watched it already: straight to where the talking begins.
    if (_returning) {
      _film.jump(filmEnd);
    } else {
      _film.addListener(_seen);
    }
  }

  /// The end was reached: the introduction is not shown again.
  void _seen() {
    if (_film.pane != Pane.begin) return;
    _film.removeListener(_seen);
    unawaited(ref.read(introSeenProvider).markIntroduction());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _film.calm = MediaQuery.disableAnimationsOf(context) ||
        MediaQuery.accessibleNavigationOf(context);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      if (_refused) unawaited(_lookAgain());
    } else if (_film.playing) {
      _film.hold();
    }
  }

  Future<void> _lookAgain() async {
    final now = await ref.read(micPermissionProvider)();
    if (mounted) setState(() => _refused = now == MicPermission.refused);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _film.dispose();
    super.dispose();
  }

  /// A tap ends as a cancelled drag that never started.
  void _letGo(double speed) {
    if (!_dragging) return;
    _dragging = false;
    _film.dragEnd(speed);
  }

  void _haveAccount() {
    unawaited(ref.read(introSeenProvider).markAccount());
    context.go('/auth/login');
  }

  Future<void> _privacy() async {
    _film.hold();
    if (kReleaseMode && !ownerApprovedPrivacyCopy) {
      await showWhoHearsYou(context);
    } else {
      await Navigator.of(context).push<void>(MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => const KeptPrivateScreen(),
      ));
    }
  }

  /// Who hears you first (nobody is recorded before reading it), then the
  /// microphone, then the conversation.
  Future<void> _begin() async {
    if (_busy) return;
    _busy = true;
    try {
      _film.hold();
      if (!await showWhoHearsYou(context,
          firstTime: true, continueLabel: 'Got it')) {
        return;
      }
      if (!mounted) return;
      var permission = await ref.read(micPermissionProvider)();
      if (permission != MicPermission.granted &&
          permission != MicPermission.refused) {
        permission = await ref.read(askForMicProvider)()
            ? MicPermission.granted
            : MicPermission.refused;
      }
      if (!mounted) return;
      setState(() => _refused = permission == MicPermission.refused);
      if (!_refused) context.go('/first');
    } finally {
      _busy = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final scale = math.min(size.width / stageWidth, size.height / 790);
    final height = size.height / scale;
    final header = math.max(MediaQuery.paddingOf(context).top / scale, 20.0);
    return Scaffold(
      resizeToAvoidBottomInset: false,
      // A Scaffold's body is loose, and a loose FittedBox never scales.
      body: SizedBox.expand(
          child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        excludeFromSemantics: true,
        onVerticalDragStart: (_) {
          _dragging = true;
          _film.dragStart();
        },
        onVerticalDragUpdate: (d) => _film.dragBy(-d.delta.dy / scale),
        onVerticalDragEnd: (d) => _letGo(-(d.primaryVelocity ?? 0) / scale),
        onVerticalDragCancel: () => _letGo(0),
        child: FilmScope(
          film: _film,
          // Drawn at one size and scaled to the phone, like a film.
          child: MediaQuery.withNoTextScaling(
            child: FittedBox(
              fit: BoxFit.fill,
              child: SizedBox(
                width: size.width / scale,
                height: height,
                child: Center(
                  child: SizedBox(
                    width: stageWidth,
                    height: height,
                    child: StageSize(
                      height: height,
                      header: header,
                      child: Stack(
                        key: _stage,
                        clipBehavior: Clip.none,
                        fit: StackFit.expand,
                        children: [
                          OpeningPane(
                            spots: _spots,
                            clip: _clip,
                            onShow: _film.play,
                            onHaveAccount: _haveAccount,
                          ),
                          const StartPane(),
                          const WordsPane(),
                          const JumblePane(),
                          const MinutePane(),
                          const CompanyPane(),
                          FinishPane(spots: _spots),
                          RememberPane(spots: _spots),
                          ComeBackPane(spots: _spots),
                          BeginPane(
                            spots: _spots,
                            refused: _refused,
                            onBegin: _begin,
                            links: [
                              if (_refused) ...[
                                LumenLink(
                                  key: const Key('welcomeSettings'),
                                  label: 'Open Settings',
                                  onPressed: () =>
                                      ref.read(openSettingsProvider)(),
                                ),
                                LumenLink(
                                  key: const Key('welcomeType'),
                                  label: 'Type instead',
                                  onPressed: () => context.go('/first'),
                                ),
                              ] else if (_returning)
                                LumenLink(
                                  key: const Key('welcomeSignIn'),
                                  label: 'I already have an account',
                                  onPressed: _haveAccount,
                                ),
                            ],
                          ),
                          Positioned(
                            left: 24,
                            right: 24,
                            bottom: 50,
                            child: FilmDock(spots: _spots),
                          ),
                          Positioned(
                            left: 0,
                            right: 0,
                            top: header,
                            child: FilmHeader(onSkip: _film.skip),
                          ),
                          // Over the row above: its sheet covers it.
                          ForgetPane(spots: _spots, onPrivacy: _privacy),
                          IgnorePointer(
                            child: CustomPaint(
                              painter: LightPainter(_film, _spots, _stage),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      )),
    );
  }
}
