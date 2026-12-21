import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../audio/clip_player.dart';
import '../../theme/lumen_colors.dart';
import '../../theme/lumen_text.dart';
import 'light.dart';
import 'scene_parts.dart';

/// The first thing anyone sees: Lumen says hello, and the dot in its name is
/// a light that speaks when touched.
class OpeningScene extends StatefulWidget {
  const OpeningScene({
    super.key,
    required this.clip,
    required this.onNext,
    required this.onHaveAccount,
  });

  final ClipPlayer clip;
  final VoidCallback onNext;
  final VoidCallback onHaveAccount;

  @override
  State<OpeningScene> createState() => _OpeningSceneState();
}

class _OpeningSceneState extends State<OpeningScene> {
  static const _greeting = "Hi, I'm Lumen. What's on your mind today?";
  static const _clip = 'assets/audio/lumen_opening.wav';
  static final _wordCount = _greeting.split(' ').length;

  late final AppLifecycleListener _lifecycle;
  Timer? _words;
  Timer? _quiet;
  int _shown = 0;
  bool _speaking = false;
  bool _heard = false;

  /// Only the last tap's answer counts.
  int _taps = 0;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onInactive: _hush);
    _greet(
        const Duration(milliseconds: 900), const Duration(milliseconds: 130));
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _words?.cancel();
    _quiet?.cancel();
    unawaited(widget.clip.stop());
    super.dispose();
  }

  void _greet(Duration after, Duration gap) {
    _words?.cancel();
    _shown = 0;
    void next() {
      setState(() => _shown++);
      if (_shown < _wordCount) _words = Timer(gap, next);
    }

    _words = Timer(after, next);
  }

  Future<void> _hear() async {
    final tap = ++_taps;
    final playing = await widget.clip.play(_clip);
    if (!playing || !mounted || tap != _taps) return;
    setState(() {
      _heard = true;
      _speaking = true;
      // The words come again in time with the voice.
      _greet(
          const Duration(milliseconds: 180), const Duration(milliseconds: 330));
    });
    _quiet?.cancel();
    _quiet = Timer(const Duration(milliseconds: 3500),
        () => setState(() => _speaking = false));
  }

  void _hush() {
    _taps++;
    _words?.cancel();
    _quiet?.cancel();
    unawaited(widget.clip.stop());
    setState(() {
      _speaking = false;
      _shown = _wordCount;
    });
  }

  void _leave(VoidCallback then) {
    _hush();
    then();
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    final short = isShortPhone(context);
    final still = MediaQuery.disableAnimationsOf(context);
    final safeTop = MediaQuery.paddingOf(context).top;
    final saidSize = short ? 25.0 : 29.0;
    return ScenePage(
      safeTop: safeTop,
      topPadding: math.max(short ? 42 : 45, (short ? 62 : 92) - safeTop),
      top: [
        Align(
          alignment: Alignment.centerLeft,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: MediaQuery.textScalerOf(context).scale(saidSize) * 11,
            ),
            child: SpokenWords(
              text: _greeting,
              shown: still ? _wordCount : _shown,
              style: LumenText.display(
                size: saidSize,
                height: 1.2,
                color: colors.lumenBody,
              ).copyWith(
                letterSpacing: -.4,
                leadingDistribution: TextLeadingDistribution.even,
              ),
            ),
          ),
        ),
        const SizedBox(height: 24),
      ],
      bottom: [
        Rise(
          order: 9,
          child: AnimatedOpacity(
            opacity: _heard ? 0 : 1,
            duration: still ? Duration.zero : const Duration(milliseconds: 400),
            child: Text(
              'Tap the light to hear it',
              textAlign: TextAlign.right,
              style: introText(context, size: 13),
            ),
          ),
        ),
        const SizedBox(height: 6),
        Rise(child: _Wordmark(speaking: _speaking, onTap: _hear)),
        Rise(
          order: 1,
          child: Align(
            alignment: Alignment.centerLeft,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 312),
              child: Text.rich(
                TextSpan(children: [
                  TextSpan(
                    text: 'A journal you talk to.',
                    style: TextStyle(
                        color: colors.ink, fontWeight: FontWeight.w500),
                  ),
                  const TextSpan(
                      text: ' It listens, remembers, and picks up where you '
                          'left off.'),
                ]),
                style: introText(context, size: 18, height: 1.42),
              ),
            ),
          ),
        ),
        const SizedBox(height: 30),
        Rise(
          order: 2,
          child: IntroButton(
            key: const Key('welcomeNext'),
            label: 'Show me',
            onPressed: () => _leave(widget.onNext),
          ),
        ),
        Rise(
          order: 3,
          child: IntroTextButton(
            key: const Key('welcomeHaveAccount'),
            label: 'I already have an account',
            onPressed: () => _leave(widget.onHaveAccount),
          ),
        ),
      ],
    );
  }
}

/// "Lumen" with the light for its full stop. A logo, so it keeps its size
/// whatever the text setting.
class _Wordmark extends StatelessWidget {
  const _Wordmark({required this.speaking, required this.onTap});

  final bool speaking;
  final VoidCallback onTap;

  static const _target = 44.0;

  @override
  Widget build(BuildContext context) {
    final size = (MediaQuery.sizeOf(context).width * .27).clamp(84.0, 104.0);
    final name = TextSpan(
      text: 'Lumen',
      style: LumenText.display(
        size: size,
        height: .9,
        color: context.lumenColors.ink,
      ).copyWith(
        letterSpacing: -3.6,
        leadingDistribution: TextLeadingDistribution.even,
      ),
    );
    final painter = TextPainter(text: name, textDirection: TextDirection.ltr)
      ..layout();
    // A full stop sits on the line: the light's bottom rests on the baseline,
    // a hair after the "n".
    const dot = 19.0;
    final light = Offset(
      painter.width + 13.2,
      painter.computeDistanceToActualBaseline(TextBaseline.alphabetic) -
          dot / 2,
    );
    // The space below belongs to the box so the whole target can be touched.
    final height = painter.height + 22;
    painter.dispose();

    return Transform.translate(
      offset: const Offset(-2.2, 0), // the L's own margin
      child: SizedBox(
        height: height,
        child: Stack(
          children: [
            Text.rich(name, textScaler: TextScaler.noScaling),
            Positioned(
              left: light.dx - _target / 2,
              top: light.dy - _target / 2,
              child: Semantics(
                button: true,
                label: 'Hear Lumen speak',
                child: GestureDetector(
                  key: const Key('introLight'),
                  behavior: HitTestBehavior.opaque,
                  onTap: onTap,
                  child: SizedBox.square(
                    dimension: _target,
                    child: Center(
                      child: LightAnchor(
                        scene: 0,
                        size: dot,
                        pulsing: true,
                        speaking: speaking,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
