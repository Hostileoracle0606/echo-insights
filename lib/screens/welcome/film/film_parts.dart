import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../theme/lumen_colors.dart';
import '../../../widgets/lumen_ui.dart';
import 'film_controller.dart';

// The pieces the introduction's panes are made of. Every time is a second of
// the narration.

/// The introduction is drawn on a page this wide and scaled to the phone.
const stageWidth = 402.0;

enum CueKind { up, fade, pop, press, sheet }

/// Something that arrives at [at] and, if [until] is given, leaves then.
class Cue extends StatelessWidget {
  const Cue.up(this.at, {super.key, this.until, required this.child})
      : kind = CueKind.up;
  const Cue.fade(this.at, {super.key, this.until, required this.child})
      : kind = CueKind.fade;
  const Cue.pop(this.at, {super.key, this.until, required this.child})
      : kind = CueKind.pop;

  /// Gives under a finger at [at].
  const Cue.press(this.at, {super.key, required this.child})
      : kind = CueKind.press,
        until = null;

  /// Slides up from the bottom of the screen.
  const Cue.sheet(this.at, {super.key, this.until, required this.child})
      : kind = CueKind.sheet;

  final double at;
  final double? until;
  final CueKind kind;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final film = FilmScope.of(context);
    final t = film.time;
    final out = until;
    if (kind == CueKind.press) {
      final give =
          film.calm ? 0.0 : math.max(0.0, 1 - (t - at - .15).abs() / .2);
      return Transform.scale(scale: 1 - .045 * give, child: child);
    }
    var into = at <= 0 ? 1.0 : clamp01((t - at) / .7);
    var away = out == null ? 0.0 : clamp01((t - out) / .4);
    if (film.calm) {
      into = into > 0 ? 1 : 0;
      away = away > 0 ? 1 : 0;
    }
    final k = easeOut(into);
    if (kind == CueKind.sheet) {
      final v = film.calm ? (away > 0 ? 0.0 : into) : k * (1 - glide(away));
      return IgnorePointer(
        ignoring: v < .9,
        child: ExcludeSemantics(
          excluding: v < .9,
          child: FractionalTranslation(
              translation: Offset(0, (1 - v) * 1.02), child: child),
        ),
      );
    }
    final opacity = k * (1 - away);
    final Matrix4 move;
    if (film.calm || kind == CueKind.fade) {
      move = Matrix4.identity();
    } else if (kind == CueKind.pop) {
      const b = 1.70158;
      final u = into - 1;
      final s = .6 + .4 * (1 + (b + 1) * u * u * u + b * u * u);
      move = Matrix4.diagonal3Values(s, s, 1);
    } else {
      move = Matrix4.translationValues(0, 18 * (1 - k) - 10 * away, 0);
    }
    return IgnorePointer(
      ignoring: opacity < .5,
      child: Opacity(
        opacity: opacity,
        child: Transform(
            alignment: Alignment.center, transform: move, child: child),
      ),
    );
  }
}

/// Words that appear as they are said: the first at [at], the rest [gap]
/// apart. [from] is how visible a word is before that.
class SaidWords extends StatelessWidget {
  const SaidWords(
    this.words, {
    super.key,
    required this.style,
    this.from = 0,
    this.align,
  });

  SaidWords.even(
    String text, {
    Key? key,
    required double at,
    double gap = .16,
    required TextStyle style,
    TextAlign? align,
  }) : this(
          [
            for (final (i, w) in text.split(' ').indexed)
              SaidWord(w, at + i * gap),
          ],
          key: key,
          style: style,
          align: align,
        );

  final List<SaidWord> words;
  final TextStyle style;
  final double from;
  final TextAlign? align;

  @override
  Widget build(BuildContext context) {
    final film = FilmScope.of(context);
    final colour = style.color ?? context.lumenColors.ink;
    return Text.rich(
      TextSpan(children: [
        for (final (i, w) in words.indexed)
          () {
            final p = clamp01((film.time - w.at) / .35);
            final k = film.calm ? (p > 0 ? 1.0 : 0.0) : easeOut(p);
            final a = from + (1 - from) * k;
            final marked =
                w.markAt == null ? 0.0 : easeOut((film.time - w.markAt!) / .7);
            return TextSpan(
              text: w.text,
              // Its own span, so an underline ends with the word.
              children: [
                if (i < words.length - 1)
                  const TextSpan(
                    text: ' ',
                    style: TextStyle(
                      decoration: TextDecoration.none,
                      backgroundColor: Color(0x00000000),
                    ),
                  ),
              ],
              style: TextStyle(
                color: colour.withValues(alpha: a),
                fontWeight: w.underline == null ? null : FontWeight.w600,
                decoration:
                    w.underline == null ? null : TextDecoration.underline,
                decorationColor: w.underline?.withValues(alpha: a),
                decorationThickness: 2,
                backgroundColor: marked > 0
                    ? const Color(0xFFF6DDBD).withValues(alpha: marked)
                    : null,
              ),
            );
          }(),
      ]),
      textAlign: align,
      style: style,
    );
  }
}

class SaidWord {
  const SaidWord(this.text, this.at, {this.underline, this.markAt});
  final String text;
  final double at;
  final Color? underline;
  final double? markAt;
}

/// A ring that spreads from something as it is used, at each of [at].
class Pulse extends StatelessWidget {
  const Pulse(
      {super.key, required this.at, required this.radius, required this.child});

  final List<double> at;
  final double radius;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final film = FilmScope.of(context);
    var u = 0.0;
    if (!film.calm) {
      for (final x in at) {
        final v = (film.time - x) / 1.1;
        if (v > 0 && v < 1) u = v;
      }
    }
    return CustomPaint(
      foregroundPainter: _PulsePainter(u, radius, context.lumenColors.amber),
      child: child,
    );
  }
}

class _PulsePainter extends CustomPainter {
  _PulsePainter(this.u, this.radius, this.color);
  final double u;
  final double radius;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (u <= 0) return;
    final inner =
        RRect.fromRectAndRadius(Offset.zero & size, Radius.circular(radius));
    canvas.drawDRRect(inner.inflate(20 * easeOut(u)), inner,
        Paint()..color = color.withValues(alpha: .42 * (1 - u)));
  }

  @override
  bool shouldRepaint(_PulsePainter old) => old.u != u;
}

/// An answer that is written out only when it is not being said.
class Caption extends StatelessWidget {
  const Caption({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final v = FilmScope.of(context).captions;
    return ClipRect(
      child: Align(
        alignment: Alignment.topLeft,
        heightFactor: v,
        child: Opacity(opacity: v, child: child),
      ),
    );
  }
}

/// A line of the conversation, and when it is said.
class Step {
  const Step(this.at, this.child);
  final double at;
  final Widget child;
}

/// Lines stacked so that the newest always rests just above [end]: the title
/// starts low and climbs as lines arrive.
class ClimbingLines extends StatelessWidget {
  const ClimbingLines(
      {super.key, required this.title, required this.steps, required this.end});

  final Widget title;
  final List<Step> steps;
  final double end;

  @override
  Widget build(BuildContext context) {
    final film = FilmScope.of(context);
    return Flow(
      delegate: _ClimbDelegate(
          [for (final s in steps) s.at], end, film.time, film.calm),
      children: [title, for (final s in steps) s.child],
    );
  }
}

class _ClimbDelegate extends FlowDelegate {
  _ClimbDelegate(this.at, this.end, this.t, this.calm);
  final List<double> at;
  final double end;
  final double t;
  final bool calm;

  @override
  BoxConstraints getConstraintsForChild(int i, BoxConstraints constraints) =>
      BoxConstraints.tightFor(width: constraints.maxWidth);

  @override
  void paintChildren(FlowPaintingContext context) {
    final tops = <double>[];
    var y = 0.0;
    for (var i = 0; i < context.childCount; i++) {
      tops.add(y);
      y += context.getChildSize(i)!.height;
    }
    double room(int step) => math.max(
        0, end - tops[step + 1] - context.getChildSize(step + 1)!.height);
    var drift = calm ? room(at.length - 1) : room(0);
    if (!calm) {
      for (var i = 1; i < at.length; i++) {
        drift += (room(i) - room(i - 1)) * glide((t - at[i] + .55) / .9);
      }
    }
    for (var i = 0; i < context.childCount; i++) {
      context.paintChild(i,
          transform: Matrix4.translationValues(0, tops[i] + drift, 0));
    }
  }

  @override
  bool shouldRepaint(_ClimbDelegate old) =>
      old.t != t || old.end != end || old.calm != calm;
}

/// One thing the light becomes on its way through the introduction.
enum Spot { lumen, mic, send, card, maya, sun, knob, begin }

class Leg {
  const Leg(this.from, this.to, this.a, this.b);
  final double from;
  final double to;
  final Spot a;
  final Spot b;
}

const legs = [
  Leg(6.7, 8.8, Spot.lumen, Spot.mic),
  Leg(31.2, 32.3, Spot.mic, Spot.send),
  Leg(37.84, 40.9, Spot.send, Spot.card),
  Leg(43.27, 44.9, Spot.card, Spot.maya),
  Leg(53.74, 54.9, Spot.maya, Spot.sun),
  Leg(67.47, 69.77, Spot.sun, Spot.knob),
  Leg(81.85, 83.2, Spot.knob, Spot.begin),
];

/// When each day of "Next time" is reached.
const dayTimes = [54.9, 57.7, 60.9, 63.8];

final _skyLine = [
  for (var i = 0; i <= 40; i++)
    () {
      final x = 62 + i * 6.95;
      // The arc over the four days: up from the left, down to the right.
      return Offset(x, _skyY(i / 40));
    }(),
];

double _skyY(double u) {
  const k = [
    (0.0, 203.5), (.1, 156.6), (.2, 115.1), (.3, 82.1), (.4, 60.0), //
    (.5, 50.4), (.6, 53.9), (.7, 70.4), (.8, 98.5), (.9, 136.4), (1.0, 181.2),
  ];
  var i = 0;
  while (i < k.length - 2 && u > k[i + 1].$1) {
    i++;
  }
  double at(int j) => k[j.clamp(0, k.length - 1)].$2;
  final f = (u - k[i].$1) / .1;
  final (p0, p1, p2, p3) = (at(i - 1), at(i), at(i + 1), at(i + 2));
  return .5 *
      (2 * p1 +
          (p2 - p0) * f +
          (2 * p0 - 5 * p1 + 4 * p2 - p3) * f * f +
          (3 * p1 - p0 - 3 * p2 + p3) * f * f * f);
}

/// Where the sun is over the days, and how far along its path (0 to 1).
(Offset, double) sunAt(double t) {
  const x = [62.0, 154.7, 247.3, 340.0];
  var px = x[0];
  for (var i = 1; i < 4; i++) {
    px += (x[i] - x[i - 1]) * glide((t - dayTimes[i] + 1.3) / 1.3);
  }
  final u = (px - 62) / 278;
  return (Offset(px, _skyY(u)), u);
}

/// The days' sky: the path the sun takes, drawn as far as it has come.
class SkyPainter extends CustomPainter {
  SkyPainter(this.t, this.colors);
  final double t;
  final LumenColors colors;

  @override
  void paint(Canvas canvas, Size size) {
    final line = Paint()
      ..color = const Color(0xFFE6DFD3)
      ..strokeWidth = 1;
    for (final x in const [62.0, 154.7, 247.3, 340.0]) {
      canvas.drawLine(
          Offset(x, _skyY((x - 62) / 278) + 4), Offset(x, 264), line);
    }
    canvas.drawLine(const Offset(0, 264), const Offset(stageWidth, 264),
        line..color = colors.border);
    final dots = Paint()..color = colors.border;
    var gone = 0.0;
    for (var i = 1; i < _skyLine.length; i++) {
      final a = _skyLine[i - 1], b = _skyLine[i];
      final d = (b - a).distance;
      while (gone < d) {
        canvas.drawCircle(Offset.lerp(a, b, gone / d)!, 1, dots);
        gone += 7;
      }
      gone -= d;
    }
    final (sun, _) = sunAt(t);
    final path = Path()..moveTo(_skyLine.first.dx, _skyLine.first.dy);
    for (final p in _skyLine.skip(1).takeWhile((p) => p.dx < sun.dx)) {
      path.lineTo(p.dx, p.dy);
    }
    path.lineTo(sun.dx, sun.dy);
    canvas.drawPath(
      path,
      Paint()
        ..color = colors.amber
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(SkyPainter old) => old.t != t;
}

/// The keys the light finds its places by.
class Spots {
  final keys = {for (final s in Spot.values) s: GlobalKey()};
}

/// Shows [child] only while the light rests in it.
class LightPlace extends StatelessWidget {
  const LightPlace(this.spot, this.spots, {super.key, required this.child});

  final Spot spot;
  final Spots spots;
  final Widget child;

  static bool holds(Spot spot, double t) {
    final arrives = legs.where((l) => l.b == spot).firstOrNull;
    final leaves = legs.where((l) => l.a == spot).firstOrNull;
    return (arrives == null || t >= arrives.to) &&
        (leaves == null || t <= leaves.from);
  }

  @override
  Widget build(BuildContext context) {
    final film = FilmScope.of(context);
    return Opacity(
      opacity: holds(spot, film.time) ? 1 : 0,
      child: KeyedSubtree(key: spots.keys[spot], child: child),
    );
  }
}

/// The one light that carries the introduction, drawn over the panes while
/// it is between two places, and as the sun.
class LightPainter extends CustomPainter {
  LightPainter(this.film, this.spots, this.stage) : super(repaint: film);

  final FilmController film;
  final Spots spots;
  final GlobalKey stage;

  static const _amber = Color(0xFFEB881F);
  static const _maya = Color(0xFFC97B3A);

  ({Offset at, double size, double glow, Color color})? _place(
      Spot spot, double t) {
    final box = spots.keys[spot]!.currentContext?.findRenderObject();
    final root = stage.currentContext?.findRenderObject();
    if (box is! RenderBox || root == null || !box.hasSize) return null;
    final to = box.getTransformTo(root);
    if (spot == Spot.sun) {
      return (
        at: MatrixUtils.transformPoint(to, sunAt(t).$1),
        size: 38,
        glow: 1,
        color: _amber
      );
    }
    return (
      at: MatrixUtils.transformPoint(to, box.size.center(Offset.zero)),
      size: box.size.width,
      glow: 0,
      color: spot == Spot.maya ? _maya : _amber
    );
  }

  @override
  void paint(Canvas canvas, Size size) {
    final t = film.time;
    final leg = legs.where((l) => t > l.from && t < l.to).firstOrNull;
    if (leg == null || film.calm) {
      if (t >= legs[4].to - (film.calm ? 1 : 0) && t <= legs[5].from) {
        final sun = _place(Spot.sun, t);
        if (sun != null) _draw(canvas, sun.at, sun.size, 1, _amber);
      }
      return;
    }
    final a = _place(leg.a, t), b = _place(leg.b, t);
    if (a == null || b == null) return;
    final p = glide((t - leg.from) / (leg.to - leg.from));
    double mix(double m, double n) => m + (n - m) * p;
    _draw(
      canvas,
      Offset.lerp(a.at, b.at, p)! + Offset(math.sin(math.pi * p) * 46, 0),
      mix(a.size, b.size),
      mix(a.glow, b.glow),
      Color.lerp(a.color, b.color, p)!,
    );
  }

  void _draw(Canvas canvas, Offset at, double d, double glow, Color color) {
    if (glow > .01) {
      canvas.drawCircle(
          at,
          d / 2 + 20 * glow,
          Paint()
            ..color = _amber.withValues(alpha: .22)
            ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 23));
      canvas.drawCircle(
          at, d / 2 + 9 * glow, Paint()..color = _amber.withValues(alpha: .18));
    }
    canvas.drawCircle(at, d / 2, Paint()..color = color);
  }

  @override
  bool shouldRepaint(LightPainter old) => false;
}

/// "But what if…" and the question, or a plain question.
class PaneTitle extends StatelessWidget {
  const PaneTitle(this.text,
      {super.key, required this.at, this.whatIf = false});

  final String text;
  final double at;
  final bool whatIf;

  @override
  Widget build(BuildContext context) => Cue.up(
        at,
        child: Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (whatIf)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text('But what if…',
                      style: lumenText(context,
                          size: 15,
                          height: 20 / 15,
                          weight: FontWeight.w600,
                          color: context.lumenColors.youLabel)),
                ),
              Semantics(
                header: true,
                child: Text(text,
                    style: lumenTitle(context).copyWith(fontSize: 36)),
              ),
            ],
          ),
        ),
      );
}
