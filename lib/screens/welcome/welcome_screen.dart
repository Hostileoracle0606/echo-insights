import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../audio/clip_player.dart';
import '../../logic/intro_stories.dart';
import '../../services/intro_seen_store.dart';
import '../../theme/lumen_colors.dart';
import 'light.dart';
import 'scene_opening.dart';
import 'scene_parts.dart';
import 'scene_talk.dart';

/// The first-run introduction: five scenes, one light. Nothing here touches
/// the network, the microphone or stored content.
class WelcomeScreen extends ConsumerStatefulWidget {
  const WelcomeScreen({super.key});

  @override
  ConsumerState<WelcomeScreen> createState() => _WelcomeScreenState();
}

class _WelcomeScreenState extends ConsumerState<WelcomeScreen> {
  static const _names = ['Opening', 'Talk', 'Remember', 'Return', 'Forget'];

  int _scene = 0;

  /// What the person picked and said, shared by the scenes.
  final _intro = IntroState();

  /// The scene fading out, if any.
  int? _leaving;

  /// Counts scene changes. A scene is built afresh each time it is shown, so
  /// it starts over by itself.
  int _visit = 0;
  bool _left = false;

  @override
  void dispose() {
    _intro.dispose();
    super.dispose();
  }

  void _go(int scene) {
    if (scene == _scene || _left) return;
    // Coming back to the talk, it starts over.
    if (scene == 1) _intro.resetTalk();
    final still = MediaQuery.disableAnimationsOf(context);
    setState(() {
      _leaving = still ? null : _scene;
      _scene = scene;
      _visit++;
    });
  }

  /// Leaves the introduction for good, once however often it is tapped. The
  /// router reads the marker, so it is set first.
  void _exit(String location) {
    if (_left) return;
    _left = true;
    unawaited(ref.read(introSeenProvider).mark());
    context.go(location);
  }

  Widget _sceneAt(int scene) => switch (scene) {
        0 => OpeningScene(
            clip: ref.read(clipPlayerProvider),
            onNext: () => _go(1),
            onHaveAccount: () => _exit('/auth/login'),
          ),
        1 => TalkScene(state: _intro, onNext: () => _go(2)),
        // Tasks 5 and 6 replace these.
        2 => _Placeholder(
            title: 'It remembers who and what matters.',
            next: 'Then what?',
            light: const LightAnchor(scene: 2, size: 24, look: LightLook.core),
            onNext: () => _go(3),
          ),
        3 => _Placeholder(
            title: 'Next time, it picks up the thread.',
            next: 'And if I want it gone?',
            light: const LightAnchor(scene: 3, size: 38, look: LightLook.sun),
            onNext: () => _go(4),
          ),
        _ => _Placeholder(
            title: 'It lets go when you ask.',
            next: 'Make it mine',
            light: const LightAnchor(scene: 4, size: 24),
            onNext: () => _exit('/auth/start'),
          ),
      };

  Widget _pane(int scene, int visit, {required bool showing}) => _ScenePane(
        key: ValueKey(visit),
        name: _names[scene],
        showing: showing,
        onGone: () {
          if (visit == _visit - 1) setState(() => _leaving = null);
        },
        child: _sceneAt(scene),
      );

  @override
  Widget build(BuildContext context) {
    final leaving = _leaving;
    return PopScope(
      canPop: _scene == 0,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) _go(_scene - 1);
      },
      child: Scaffold(
        body: LightStage(
          scene: _scene,
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (leaving != null) _pane(leaving, _visit - 1, showing: false),
              _pane(_scene, _visit, showing: true),
              // This is the first route, so iOS offers no edge swipe of its
              // own.
              if (_scene > 0)
                Positioned(
                  left: 0,
                  top: 0,
                  bottom: 0,
                  width: 20,
                  child: GestureDetector(
                    excludeFromSemantics: true,
                    behavior: HitTestBehavior.translucent,
                    onHorizontalDragEnd: (d) {
                      if ((d.primaryVelocity ?? 0) > 300) _go(_scene - 1);
                    },
                  ),
                ),
              Positioned(
                left: 0,
                right: 0,
                top: introBarBottom(context) - 44,
                height: 44,
                child: _Bar(
                  scene: _scene,
                  onBack: () => _go(_scene - 1),
                  onSkip: () => _exit('/auth/start'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// One scene coming in or going out, and the entrance its [Rise]s follow.
class _ScenePane extends StatefulWidget {
  const _ScenePane({
    super.key,
    required this.name,
    required this.showing,
    required this.onGone,
    required this.child,
  });

  final String name;
  final bool showing;
  final VoidCallback onGone;
  final Widget child;

  @override
  State<_ScenePane> createState() => _ScenePaneState();
}

class _ScenePaneState extends State<_ScenePane> with TickerProviderStateMixin {
  late final AnimationController _enter =
      AnimationController(vsync: this, duration: SceneEntrance.duration)
        ..addListener(_welcomeTouch);
  late final AnimationController _leave = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 220), value: 1)
    ..addStatusListener((status) {
      if (status == AnimationStatus.dismissed) widget.onGone();
    });

  /// Mostly gone before the next scene's headline appears in its place.
  late final Animation<double> _fadeOut =
      _leave.drive(CurveTween(curve: Curves.easeInQuad));

  /// Fades in 120 to 470 ms after the change. It takes no touches before
  /// that, so a second tap on the last scene's button does not land here.
  static const _faded = 470 / 1700;
  late final Animation<double> _fadeIn = _enter.drive(CurveTween(
      curve: const Interval(120 / 1700, _faded, curve: Curves.ease)));
  bool _touchable = false;

  void _welcomeTouch() {
    if (!_touchable && _enter.value >= _faded) {
      setState(() => _touchable = true);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _touchable = true;
      _enter.value = 1;
    } else if (_enter.isDismissed) {
      _enter.forward();
    }
  }

  @override
  void didUpdateWidget(_ScenePane old) {
    super.didUpdateWidget(old);
    if (old.showing && !widget.showing) {
      _enter.stop();
      _leave.reverse();
    }
  }

  @override
  void dispose() {
    _enter.dispose();
    _leave.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
        excluding: !widget.showing,
        child: IgnorePointer(
          ignoring: !widget.showing || !_touchable,
          child: Semantics(
            // VoiceOver moves to the new scene and says its name.
            scopesRoute: true,
            namesRoute: true,
            explicitChildNodes: true,
            label: widget.name,
            child: FadeTransition(
              opacity: _fadeOut,
              child: FadeTransition(
                opacity: _fadeIn,
                child: SceneEntrance(entrance: _enter, child: widget.child),
              ),
            ),
          ),
        ),
      );
}

/// Back, how far along you are, and Skip. Absent from the opening.
class _Bar extends StatelessWidget {
  const _Bar({required this.scene, required this.onBack, required this.onSkip});

  final int scene;
  final VoidCallback onBack;
  final VoidCallback onSkip;

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    final still = MediaQuery.disableAnimationsOf(context);
    Duration ms(int n) => still ? Duration.zero : Duration(milliseconds: n);
    return IgnorePointer(
      ignoring: scene == 0,
      child: ExcludeSemantics(
        excluding: scene == 0,
        child: AnimatedOpacity(
          opacity: scene == 0 ? 0 : 1,
          duration: ms(400),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 12, 0),
            child: Row(
              children: [
                Semantics(
                  button: true,
                  label: 'Back',
                  child: GestureDetector(
                    key: const Key('welcomeBack'),
                    behavior: HitTestBehavior.opaque,
                    onTap: onBack,
                    child: SizedBox.square(
                      dimension: 44,
                      child: Center(
                        child: CustomPaint(
                          size: const Size(11, 18),
                          painter: _Chevron(colors.mutedForeground),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                for (var i = 1; i <= 4; i++)
                  AnimatedContainer(
                    duration: ms(500),
                    curve: introEase,
                    margin: const EdgeInsets.only(right: 5),
                    width: i == scene ? 30 : 16,
                    height: 3,
                    decoration: BoxDecoration(
                      color: i <= scene ? colors.ink : colors.border,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                const Spacer(),
                Semantics(
                  button: true,
                  child: GestureDetector(
                    key: const Key('welcomeSkip'),
                    behavior: HitTestBehavior.opaque,
                    onTap: onSkip,
                    child: Container(
                      height: 44,
                      constraints: const BoxConstraints(minWidth: 44),
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      alignment: Alignment.center,
                      child: Text(
                        'Skip',
                        style: introText(context, size: 14, height: 1.2),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Chevron extends CustomPainter {
  _Chevron(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) => canvas.drawPath(
        Path()
          ..moveTo(9, 2)
          ..lineTo(2, 9)
          ..lineTo(9, 16),
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.2
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round,
      );

  @override
  bool shouldRepaint(_Chevron old) => color != old.color;
}

class _Placeholder extends StatelessWidget {
  const _Placeholder({
    required this.title,
    required this.next,
    required this.light,
    required this.onNext,
  });

  final String title;
  final String next;
  final LightAnchor light;
  final VoidCallback onNext;

  @override
  Widget build(BuildContext context) => ScenePage(
        top: [Rise(child: Text(title, style: introTitle(context)))],
        bottom: [
          Center(
            child: Padding(padding: const EdgeInsets.all(28), child: light),
          ),
          Rise(
            order: 5,
            child: IntroButton(
              key: const Key('welcomeNext'),
              label: next,
              onPressed: onNext,
            ),
          ),
        ],
      );
}
