import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart' hide Step;

import '../../../audio/clip_player.dart';
import '../../../theme/lumen_colors.dart';
import '../../../theme/lumen_text.dart';
import '../../../widgets/lumen_ui.dart';
import 'film_controller.dart';
import 'film_panes.dart';
import 'film_parts.dart';

// The two ends of the introduction: the opening, and the hand-off into the
// first conversation; and the row of controls above them.

/// The rounded letters Lumen greets with. It comes with iOS; Flutter cannot
/// reach SF Rounded by name.
const roundedFont = 'Arial Rounded MT Bold';

/// "Lumen" and its light. Tapped, the light says hello.
class OpeningPane extends StatefulWidget {
  const OpeningPane({
    super.key,
    required this.spots,
    required this.clip,
    required this.onShow,
    required this.onHaveAccount,
  });

  final Spots spots;
  final ClipPlayer clip;
  final VoidCallback onShow;
  final VoidCallback onHaveAccount;

  @override
  State<OpeningPane> createState() => _OpeningPaneState();
}

class _OpeningPaneState extends State<OpeningPane>
    with TickerProviderStateMixin {
  /// The hello, from the tap to the light being back at rest.
  late final AnimationController _hello = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 4800));
  late final AnimationController _lift = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 900));
  bool _speaking = false;
  bool _leaving = false;

  @override
  void initState() {
    super.initState();
    _hello.addStatusListener((status) {
      if (status == AnimationStatus.completed && mounted) {
        setState(() => _speaking = false);
      }
    });
  }

  @override
  void dispose() {
    if (_speaking) unawaited(widget.clip.stop());
    _hello.dispose();
    _lift.dispose();
    super.dispose();
  }

  void _hear() {
    if (_leaving) return;
    setState(() => _speaking = true);
    unawaited(widget.clip.play('assets/audio/lumen_opening.wav'));
    _hello.forward(from: 0);
    MediaQuery.disableAnimationsOf(context) ? _lift.value = 1 : _lift.forward();
  }

  Future<void> _show() async {
    if (_leaving) return;
    _leaving = true;
    if (_speaking) unawaited(widget.clip.stop());
    if (_lift.value > 0) {
      setState(() => _speaking = false);
      _hello.value = 0;
      if (MediaQuery.disableAnimationsOf(context)) {
        _lift.value = 0;
      } else {
        await _lift.reverse();
      }
    }
    _leaving = false;
    if (mounted) widget.onShow();
  }

  void _haveAccount() {
    if (_speaking) unawaited(widget.clip.stop());
    widget.onHaveAccount();
  }

  // Seconds into the hello, and where the light is then: right, down, scale.
  static const _path = [
    (.0, 0.0, 0.0, 1.0), (.029, 0.0, 0.0, 1.3), (.167, -298.0, 110.0, .5), //
    (.219, -230.0, 110.0, .5), (.265, -168.0, 110.0, .5),
    (.306, -21.0, 110.0, .5), (.315, -21.0, 110.0, .5),
    (.41, -311.0, 160.0, .5), (.458, -162.0, 160.0, .5),
    (.508, -104.0, 160.0, .5), (.546, -7.0, 160.0, .5),
    (.554, -7.0, 160.0, .5), (.629, -287.0, 210.0, .5),
    (.677, -173.0, 210.0, .5), (.725, -32.0, 210.0, .5),
    (.754, -32.0, 210.0, .5), (.821, 17.0, 180.0, .62),
    (.938, 0.0, -9.0, 1.12), (1.0, 0.0, 0.0, 1.0),
  ];

  static (Offset, double) _lightAt(double u) {
    var i = 0;
    while (i < _path.length - 2 && u > _path[i + 1].$1) {
      i++;
    }
    final a = _path[i], b = _path[i + 1];
    final f = glide((u - a.$1) / (b.$1 - a.$1));
    return (
      Offset(a.$2 + (b.$2 - a.$2) * f, a.$3 + (b.$3 - a.$3) * f),
      a.$4 + (b.$4 - a.$4) * f,
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    final film = FilmScope.of(context);
    final still = MediaQuery.disableAnimationsOf(context);
    final muted = lumenText(context,
            size: 26, height: 36 / 26, color: colors.mutedForeground)
        .copyWith(letterSpacing: -.4);
    return PaneFrame(
      pane: Pane.open,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 0, 24, 46),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.end,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Stack(
              clipBehavior: Clip.none,
              children: [
                AnimatedBuilder(
                  animation: _lift,
                  builder: (_, child) => Transform.translate(
                    offset: Offset(
                        0,
                        -188 *
                            const Cubic(.3, 1.25, .4, 1)
                                .transform(_lift.value)),
                    child: child,
                  ),
                  child: _wordmark(context, still),
                ),
                Positioned(
                  left: 0,
                  right: 0,
                  top: -21,
                  child: AnimatedBuilder(
                    animation: Listenable.merge([_hello, _lift]),
                    builder: (context, _) => _lift.value == 0
                        ? const SizedBox.shrink()
                        : Opacity(
                            opacity: _leaving ? _lift.value : 1,
                            child: _greeting(context, still),
                          ),
                  ),
                ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.only(left: 7, top: 16),
              child: Text.rich(
                TextSpan(children: [
                  TextSpan(
                    text: 'A journal you talk to.\n',
                    style: TextStyle(
                        color: colors.ink, fontWeight: FontWeight.w500),
                  ),
                  const TextSpan(
                      text: 'It listens, remembers, and\n'
                          'picks up where you left off.'),
                ]),
                style: muted,
              ),
            ),
            const SizedBox(height: 32),
            Opacity(
              opacity: 1 - clamp01(film.time / .4),
              child: LumenButton(
                key: const Key('welcomeShow'),
                label: 'Show me',
                onPressed: _show,
              ),
            ),
            LumenLink(
              key: const Key('welcomeHaveAccount'),
              label: 'I already have an account',
              onPressed: _haveAccount,
            ),
          ],
        ),
      ),
    );
  }

  Widget _wordmark(BuildContext context, bool still) {
    final colors = context.lumenColors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          height: 112,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Positioned(
                left: 2.5,
                top: 0,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Semantics(
                      header: true,
                      child: Text(
                        'Lumen',
                        softWrap: false,
                        style: LumenText.display(
                          size: 124,
                          height: 112 / 124,
                          color: colors.ink,
                        ).copyWith(
                          letterSpacing: -4.5,
                          leadingDistribution: TextLeadingDistribution.even,
                        ),
                      ),
                    ),
                    Semantics(
                      button: true,
                      label: 'Hear Lumen speak',
                      excludeSemantics: true,
                      onTap: _hear,
                      child: GestureDetector(
                        key: const Key('welcomeLight'),
                        behavior: HitTestBehavior.opaque,
                        onTap: _hear,
                        child: Transform.translate(
                          offset: const Offset(-4, 1),
                          child: SizedBox.square(
                            dimension: 44,
                            child: Center(
                              child: AnimatedBuilder(
                                animation: _hello,
                                builder: (_, child) {
                                  if (still || !_hello.isAnimating) {
                                    return child!;
                                  }
                                  final (at, size) = _lightAt(_hello.value);
                                  return Transform.translate(
                                    offset: at,
                                    child: Transform.scale(
                                        scale: size, child: child),
                                  );
                                },
                                child: LightPlace(
                                  Spot.lumen,
                                  widget.spots,
                                  child: const LightDot(size: 24),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        Text(
          _speaking ? 'Lumen is speaking' : 'Tap the light to hear it',
          textAlign: TextAlign.right,
          style: lumenText(context, size: 14),
        ),
      ],
    );
  }

  static const _words = [
    [('Hi,', .85), ("I'm", 1.07), ('Lumen.', 1.27)],
    [("What's", 2.0), ('on', 2.24), ('your', 2.42)],
    [('mind', 3.05), ('today?', 3.28)],
  ];

  Widget _greeting(BuildContext context, bool still) {
    final colors = context.lumenColors;
    final t = _hello.value * 4.8;
    TextSpan word(String text, double at) {
      final k = still ? 1.0 : easeOut(t - at);
      return TextSpan(
        text: text,
        style: TextStyle(
          color: Color.lerp(colors.amber, colors.lumenBody, k)!
              .withValues(alpha: clamp01(k * 1.4)),
          shadows: [
            if (k > 0 && k < 1)
              Shadow(
                  color: colors.amber.withValues(alpha: .8 * (1 - k)),
                  blurRadius: 22 * (1 - k)),
          ],
        ),
      );
    }

    return Semantics(
      liveRegion: true,
      label: "Hi, I'm Lumen. What's on your mind today?",
      child: ExcludeSemantics(
        child: Text.rich(
          TextSpan(children: [
            for (final (i, line) in _words.indexed) ...[
              for (final (j, w) in line.indexed)
                word('${w.$1}${j == line.length - 1 ? '' : ' '}', w.$2),
              if (i < _words.length - 1) const TextSpan(text: '\n'),
            ],
          ]),
          textAlign: TextAlign.center,
          style: const TextStyle(
            fontFamily: roundedFont,
            fontSize: 39,
            height: 48 / 39,
            letterSpacing: -.3,
            fontWeight: FontWeight.w400,
            leadingDistribution: TextLeadingDistribution.even,
          ),
        ),
      ),
    );
  }
}

/// Where the introduction ends and the first conversation begins.
class BeginPane extends StatelessWidget {
  const BeginPane({
    super.key,
    required this.spots,
    required this.refused,
    required this.onBegin,
    this.links = const [],
  });

  final Spots spots;

  /// The microphone is off for Lumen.
  final bool refused;
  final VoidCallback onBegin;

  /// Other ways on, below the microphone.
  final List<Widget> links;

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    final greeting =
        LumenText.display(size: 43, height: 1.1, color: colors.lumenBody)
            .copyWith(
                letterSpacing: -1,
                leadingDistribution: TextLeadingDistribution.even);
    return PaneFrame(
      pane: Pane.begin,
      child: Padding(
        padding: EdgeInsets.fromLTRB(24, StageSize.of(context).top, 24, 46),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Spacer(),
            const Align(
              alignment: Alignment.centerLeft,
              child: Cue.fade(83.3, child: SpeakerLabel.lumen()),
            ),
            Semantics(
              header: true,
              child: SaidWords(const [
                SaidWord("What's", 83.45),
                SaidWord('on\nyour', 83.57),
                SaidWord('mind', 83.81),
                SaidWord('today?', 83.93),
              ], style: greeting),
            ),
            const SizedBox(height: 22),
            Cue.up(
              83.7,
              child: Text(
                'We have about three minutes for this first one. '
                "There's nothing to sign up for yet.",
                style: lumenText(context, size: 17),
              ),
            ),
            const Spacer(),
            Cue.up(
              82.2,
              child: Pressable(
                key: const Key('welcomeBegin'),
                onPressed: onBegin,
                child: DockCard(
                  label: Cue.fade(
                    83.4,
                    child: Text(refused
                        ? 'The microphone is off. You can still type.'
                        : "Begin when you're ready"),
                  ),
                  child: Pulse(
                    at: const [83.7],
                    radius: 28,
                    child: LightPlace(
                      Spot.begin,
                      spots,
                      child: LumenMic(off: refused),
                    ),
                  ),
                ),
              ),
            ),
            SizedBox(
              height: 52,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [for (final link in links) Flexible(child: link)],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Back, Lumen's voice, how far along the film is, pause, and Skip.
class FilmHeader extends StatelessWidget {
  const FilmHeader({super.key, required this.onSkip});

  final VoidCallback onSkip;

  static const _parts = [Pane.start, Pane.remember, Pane.comeBack, Pane.forget];

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    final film = FilmScope.of(context);
    final t = film.time;
    final v = clamp01((t - 1.4) / .8);
    final skip = 1 - clamp01((t - Pane.begin.from) / .5);
    Widget button(
      String label,
      VoidCallback onTap,
      Widget child, {
      Key? key,
      bool? toggled,
    }) =>
        Semantics(
          key: key,
          button: toggled == null,
          toggled: toggled,
          label: label,
          excludeSemantics: true,
          onTap: onTap,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: SizedBox(height: 44, child: Center(child: child)),
          ),
        );
    return IgnorePointer(
      ignoring: v < .5,
      child: ExcludeSemantics(
        excluding: v < .5,
        child: Opacity(
          opacity: v,
          child: SizedBox(
            height: 44,
            child: Stack(children: [
              Positioned(
                left: 10,
                child: LumenBack(
                    key: const Key('welcomeBack'), onPressed: film.back),
              ),
              Positioned(
                left: 54,
                width: 44,
                child: button(
                  "Lumen's voice",
                  film.toggleSound,
                  Icon(
                      film.sound
                          ? Icons.volume_up_outlined
                          : Icons.volume_off_outlined,
                      size: 21,
                      color: colors.mutedForeground),
                  key: const Key('welcomeSound'),
                  toggled: film.sound,
                ),
              ),
              Positioned(
                left: 141,
                top: 20,
                child: ExcludeSemantics(
                  child: Row(children: [
                    for (var i = 0; i < 4; i++)
                      Container(
                        width: 26,
                        height: 3,
                        margin: const EdgeInsets.only(right: 5),
                        alignment: Alignment.centerLeft,
                        decoration: BoxDecoration(
                          color: colors.border,
                          borderRadius: BorderRadius.circular(2),
                        ),
                        child: Container(
                          width: 26 *
                              clamp01((t - _parts[i].from) /
                                  ((i == 3
                                          ? Pane.begin.from
                                          : _parts[i + 1].from) -
                                      _parts[i].from)),
                          decoration: BoxDecoration(
                            color: colors.ink,
                            borderRadius: BorderRadius.circular(2),
                          ),
                        ),
                      ),
                  ]),
                ),
              ),
              Positioned(
                right: 62,
                width: 44,
                child: button(
                  film.playing ? 'Pause' : 'Play',
                  film.toggle,
                  Icon(
                      film.playing
                          ? Icons.pause_rounded
                          : Icons.play_arrow_rounded,
                      size: 24,
                      color: colors.mutedForeground),
                  key: const Key('welcomePlay'),
                ),
              ),
              if (skip > 0)
                Positioned(
                  right: 16,
                  child: Opacity(
                    opacity: math.max(0, skip),
                    child: button(
                      'Skip',
                      onSkip,
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        child:
                            Text('Skip', style: lumenText(context, size: 14)),
                      ),
                      key: const Key('welcomeSkip'),
                    ),
                  ),
                ),
            ]),
          ),
        ),
      ),
    );
  }
}
