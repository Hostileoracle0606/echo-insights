import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show PathMetric;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../../logic/intro_stories.dart';
import '../../theme/lumen_colors.dart';
import '../../theme/lumen_text.dart';
import 'light.dart';
import 'scene_parts.dart';

/// Scene three: drag the light along its arc through four stops in time, and
/// Lumen's opening line changes with each.
class ReturnScene extends StatefulWidget {
  const ReturnScene({super.key, required this.state, required this.onNext});

  final IntroState state;
  final VoidCallback onNext;

  @override
  State<ReturnScene> createState() => _ReturnSceneState();
}

class _ReturnSceneState extends State<ReturnScene>
    with SingleTickerProviderStateMixin {
  /// The prototype's arc: its margins, and how far it reaches.
  static const _side = 46.0;
  static const _last = 3;

  late final Ticker _ticker;

  /// How far along, 0 to 100, as the prototype's range.
  double _v = 0;

  /// While easing, what is drawn lies [_alpha] of the way from the step
  /// before to the latest one, so a 120 Hz screen moves on every frame.
  double _prev = 0;
  double _alpha = 1;
  double _to = 0;
  int _stop = 0;
  int? _finger;
  double _skyWidth = 1;
  bool _still = false;
  double _lastMs = 0;
  double _owed = 0;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _still = MediaQuery.disableAnimationsOf(context);
    if (_still && _ticker.isActive) {
      _ticker.stop();
      _v = _to;
    }
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  static double _valueOf(int stop) => stop * 100 / _last;

  void _setV(double v, {double? from, double alpha = 1}) {
    _v = v.clamp(0.0, 100.0);
    _prev = from ?? _v;
    _alpha = alpha;
    final stop = IntroState.stopFor(_v / 100);
    if (stop != _stop) {
      _stop = stop;
      unawaited(HapticFeedback.selectionClick());
    }
    setState(() {});
  }

  /// The light follows the finger straight, with no easing.
  void _follow(PointerEvent e) {
    final f = (e.localPosition.dx - _side) / (_skyWidth - 2 * _side);
    _setV(f.clamp(0.0, 1.0) * 100);
  }

  /// Eases on to [stop]; under reduced motion it jumps.
  void _settleOn(int stop) {
    _to = _valueOf(stop.clamp(0, _last));
    if (_still) {
      _setV(_to);
      return;
    }
    if (_ticker.isActive) return;
    _lastMs = 0;
    _owed = 0;
    _ticker.start();
  }

  void _onTick(Duration elapsed) {
    final ms = elapsed.inMicroseconds / 1000;
    _owed += ms - _lastMs;
    _lastMs = ms;
    var v = _v;
    var before = _prev;
    var steps = 0;
    // The prototype closes 22% of the gap each frame at 60 Hz.
    while (_owed >= 1000 / 60 && steps < 6) {
      before = v;
      v += (_to - v) * .22;
      if ((_to - v).abs() < .4) v = _to;
      _owed -= 1000 / 60;
      steps++;
    }
    if (_owed >= 1000 / 60) _owed = 0;
    if (v == _to) {
      _setV(v);
      _ticker.stop();
    } else {
      _setV(v, from: before, alpha: _owed / (1000 / 60));
    }
  }

  void _down(PointerDownEvent e) {
    if (_finger != null) return;
    _finger = e.pointer;
    _ticker.stop();
    _follow(e);
  }

  void _move(PointerMoveEvent e) {
    if (e.pointer == _finger) _follow(e);
  }

  void _lift(PointerEvent e) {
    if (e.pointer != _finger) return;
    _finger = null;
    _settleOn(IntroState.stopFor(_v / 100));
  }

  /// Screen-reader steps between stops.
  void _step(int by) => _settleOn(_stop + by);

  /// A point on the arc, [f] from 0 to 1 of the way, in a sky [w] by [h].
  static Offset arcAt(double f, double w, double h) {
    final base = h - 14, rise = h - 66;
    return Offset(
      _side + f * (w - 2 * _side),
      base - 24 - math.sin(math.pi * (.12 + f * .76)) * (rise - 12),
    );
  }

  @override
  Widget build(BuildContext context) {
    final short = isShortPhone(context);
    final colors = context.lumenColors;
    final plainText = MediaQuery.textScalerOf(context).scale(10) <= 10;
    final still = MediaQuery.disableAnimationsOf(context);
    final story = widget.state.story;
    final said = '${introStops[_stop]}. ${story.openings[_stop]}';
    String at(int stop) {
      final s = stop.clamp(0, _last);
      return '${introStops[s]}. ${story.openings[s]}';
    }

    // The prototype lets the sky shrink to fit, from 236 down to 150.
    final skyHeight =
        (MediaQuery.sizeOf(context).height - 494).clamp(150.0, 236.0);

    return ScenePage(
      top: [
        Rise(
          child: Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Text(
              plainText
                  ? 'Next time, it picks\nup the thread.'
                  : 'Next time, it picks up the thread.',
              style: introTitle(context),
            ),
          ),
        ),
        Rise(
          order: 1,
          child: Text('Drag the light forward.',
              style: introText(context, size: short ? 14 : 15)),
        ),
        FullBleed(
          child: Rise(
            order: 2,
            child: Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Semantics(
                key: const Key('timeSky'),
                container: true,
                excludeSemantics: true,
                label: 'Move through time',
                value: said,
                increasedValue: at(_stop + 1),
                decreasedValue: at(_stop - 1),
                onIncrease: () => _step(1),
                onDecrease: () => _step(-1),
                child: SizedBox(
                  height: skyHeight,
                  // Wins at once, so neither the page nor the edge swipe
                  // takes the drag.
                  child: RawGestureDetector(
                    behavior: HitTestBehavior.opaque,
                    gestures: {
                      EagerGestureRecognizer:
                          GestureRecognizerFactoryWithHandlers<
                              EagerGestureRecognizer>(
                        EagerGestureRecognizer.new,
                        (_) {},
                      ),
                    },
                    child: Listener(
                      behavior: HitTestBehavior.opaque,
                      onPointerDown: _down,
                      onPointerMove: _move,
                      onPointerUp: _lift,
                      onPointerCancel: _lift,
                      child: LayoutBuilder(
                        builder: (context, box) {
                          _skyWidth = box.maxWidth;
                          final f = (_prev + (_v - _prev) * _alpha) / 100;
                          final sun = arcAt(f, box.maxWidth, skyHeight);
                          return ClipRect(
                            child: Stack(
                              children: [
                                Positioned.fill(
                                  child: CustomPaint(
                                    painter: _Arc(
                                      progress: f,
                                      dots: colors.border,
                                      trail: colors.amber,
                                    ),
                                  ),
                                ),
                                Positioned(
                                  left: sun.dx - 19,
                                  top: sun.dy - 19,
                                  child: const LightAnchor(
                                    scene: 3,
                                    size: 38,
                                    look: LightLook.sun,
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        Rise(
          order: 2,
          child: ExcludeSemantics(
            child: Padding(
              padding: EdgeInsets.only(top: 9, bottom: short ? 12 : 20),
              child: Wrap(
                alignment: WrapAlignment.spaceBetween,
                runSpacing: 4,
                spacing: 8,
                children: [
                  for (final (i, name) in introStops.indexed)
                    AnimatedDefaultTextStyle(
                      duration: still
                          ? Duration.zero
                          : const Duration(milliseconds: 300),
                      style: introText(
                        context,
                        size: 13,
                        color: i == _stop ? colors.ink : null,
                        weight: i == _stop ? FontWeight.w600 : null,
                      ),
                      child: Text(name),
                    ),
                ],
              ),
            ),
          ),
        ),
        Rise(
          order: 3,
          child: ExcludeSemantics(
            child: ShadowCard(
              minHeight: short ? 120 : 112,
              padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  WhoLabel(
                    label: 'Lumen',
                    dot: colors.sage,
                    color: colors.lumenLabel,
                    bottom: 10,
                  ),
                  SwapIn(
                    id: _stop,
                    child: Text(
                      story.openings[_stop],
                      key: const Key('openingLine'),
                      style: LumenText.display(
                        size: short ? 19 : 22,
                        height: 1.27,
                        color: colors.lumenBody,
                      ).copyWith(
                          leadingDistribution: TextLeadingDistribution.even),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        Rise(
          order: 4,
          child: Padding(
            padding: EdgeInsets.fromLTRB(2, short ? 12 : 16, 2, 14),
            child: Text(
              'When you open a new conversation, Lumen can pick up where you '
              'left off. It never messages you in between.',
              style: introText(context, size: 13),
            ),
          ),
        ),
      ],
      bottom: [
        Rise(
          order: 5,
          child: IntroButton(
            key: const Key('welcomeNext'),
            label: 'And if I want it gone?',
            onPressed: widget.onNext,
          ),
        ),
      ],
    );
  }
}

/// The dotted arc, the amber trail behind the light, and the ground line.
class _Arc extends CustomPainter {
  _Arc({required this.progress, required this.dots, required this.trail});

  final double progress;
  final Color dots;
  final Color trail;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path();
    for (var i = 0; i <= 40; i++) {
      final p = _ReturnSceneState.arcAt(i / 40, size.width, size.height);
      i == 0 ? path.moveTo(p.dx, p.dy) : path.lineTo(p.dx, p.dy);
    }
    final PathMetric metric = path.computeMetrics().first;

    // Dots one unit long, every eight, with round caps.
    final dot = Paint()
      ..color = dots
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..strokeCap = StrokeCap.round;
    for (var d = 0.0; d < metric.length; d += 8) {
      canvas.drawPath(
          metric.extractPath(d, math.min(d + 1, metric.length)), dot);
    }

    if (progress > .01) {
      canvas.drawPath(
        metric.extractPath(0, metric.length * progress),
        Paint()
          ..color = trail
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..strokeCap = StrokeCap.round,
      );
    }
    final ground = size.height - 14;
    canvas.drawLine(
      Offset(0, ground),
      Offset(size.width, ground),
      Paint()
        ..color = dots
        ..strokeWidth = 1,
    );
  }

  @override
  bool shouldRepaint(_Arc old) =>
      progress != old.progress || dots != old.dots || trail != old.trail;
}
