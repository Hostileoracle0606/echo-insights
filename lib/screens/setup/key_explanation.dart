import 'dart:ui' show PathMetric;

import 'package:flutter/material.dart';

import '../../crypto_ui/recovery_copy.dart';
import '../../crypto_ui/recovery_widgets.dart';
import '../../theme/lumen_colors.dart';
import '../welcome/scene_parts.dart';

/// The first step of key setup: what the key is, before any word is shown.
/// Presentation only; `RecoverySetupScreen` owns the flow.
class KeyExplanation extends StatefulWidget {
  const KeyExplanation({
    super.key,
    required this.copy,
    required this.busy,
    required this.onContinue,
    required this.onBack,
    this.error,
  });

  final KeyExplanationCopy copy;
  final bool busy;
  final VoidCallback onContinue;
  final VoidCallback onBack;
  final String? error;

  @override
  State<KeyExplanation> createState() => _KeyExplanationState();
}

class _KeyExplanationState extends State<KeyExplanation>
    with SingleTickerProviderStateMixin {
  /// The page's entrance and then the handwriting on the paper.
  static const _time = Duration(milliseconds: 3310);

  late final AnimationController _enter =
      AnimationController(vsync: this, duration: _time);
  late final CurvedAnimation _scene = CurvedAnimation(
    parent: _enter,
    curve: Interval(
        0, SceneEntrance.duration.inMilliseconds / _time.inMilliseconds),
  );

  /// The one question that is open.
  int? _open;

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
    _scene.dispose();
    _enter.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final short = isShortPhone(context);
    final copy = widget.copy;
    final plainText = MediaQuery.textScalerOf(context).scale(10) <= 10;
    final body = introText(context, size: short ? 14 : 15);
    return Scaffold(
      body: SceneEntrance(
        entrance: _scene,
        child: ScenePage(
          safeTop: MediaQuery.paddingOf(context).top,
          topPadding: short ? 20 : 31,
          top: [
            Rise(
              child: Semantics(
                header: true,
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Text(
                    (plainText ? copy.titleBroken : null) ?? copy.title,
                    style: introTitle(context),
                  ),
                ),
              ),
            ),
            Rise(
              order: 1,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 12,
                children: [
                  for (final p in copy.paragraphs) Text(p, style: body),
                ],
              ),
            ),
            Rise(order: 2, child: _Paper(writing: _enter, time: _time)),
            if (copy.questions.isNotEmpty)
              Rise(
                order: 3,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final (i, q) in copy.questions.indexed)
                      _Question(
                        question: q.question,
                        answer: q.answer,
                        open: _open == i,
                        last: i == copy.questions.length - 1,
                        onTap: () =>
                            setState(() => _open = _open == i ? null : i),
                      ),
                  ],
                ),
              ),
            const Rise(
              order: 3,
              child: Padding(
                padding: EdgeInsets.only(top: 14, bottom: 14),
                child: LossWarning(),
              ),
            ),
          ],
          bottom: [
            if (widget.error != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: RecoveryErrorText(widget.error!),
              ),
            Rise(
              order: 4,
              child: IntroButton(
                key: const Key('explainContinue'),
                label: RecoveryCopy.explainContinue,
                busy: widget.busy,
                onPressed: widget.onContinue,
              ),
            ),
            Rise(
              order: 5,
              child: IntroTextButton(
                key: const Key('explainBack'),
                label: RecoveryCopy.explainBack,
                onPressed: widget.onBack,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// A sheet with twelve numbered lines that write themselves in: what to have
/// ready. It holds no words and is not read out.
class _Paper extends StatelessWidget {
  const _Paper({required this.writing, required this.time});

  final Animation<double> writing;
  final Duration time;

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    final short = isShortPhone(context);
    final gap = short ? 14.0 : 15.0;
    final number = introText(context, size: 12);
    Widget line(int i) => SizedBox(
          height: 25,
          child: DecoratedBox(
            decoration: BoxDecoration(
              border:
                  Border(bottom: BorderSide(color: colors.border, width: 1.5)),
            ),
            child: Stack(
              children: [
                Text('${i + 1}', style: number),
                Positioned(
                  left: 17,
                  bottom: 1,
                  width: 62,
                  height: 17,
                  child: CustomPaint(
                    painter: _Squiggle(
                      writing: writing,
                      // Each a little after the one before, from one second.
                      from: (1000 + 160 * i) / time.inMilliseconds,
                      to: (1550 + 160 * i) / time.inMilliseconds,
                      other: i.isOdd,
                      color: colors.ink,
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
    return ExcludeSemantics(
      child: MediaQuery.withNoTextScaling(
        child: Container(
          margin:
              EdgeInsets.only(top: short ? 14 : 22, bottom: short ? 10 : 14),
          decoration: BoxDecoration(
            color: colors.card,
            borderRadius: const BorderRadius.horizontal(
                left: Radius.circular(6), right: Radius.circular(20)),
            border: Border.all(color: colors.border),
            boxShadow: const [
              BoxShadow(color: ShadowCard.shadow, offset: Offset(0, 6))
            ],
          ),
          child: Stack(
            children: [
              // The margin rule.
              Positioned(
                left: 12,
                top: 0,
                bottom: 0,
                width: 1,
                child: ColoredBox(color: colors.amber.withValues(alpha: .4)),
              ),
              Padding(
                padding: EdgeInsets.fromLTRB(
                    26, short ? 12 : 18, 18, short ? 12 : 18),
                child: Column(
                  spacing: short ? 9 : 15,
                  children: [
                    for (var row = 0; row < 4; row++)
                      Row(
                        spacing: gap,
                        children: [
                          for (var i = row * 3; i < row * 3 + 3; i++)
                            Expanded(child: line(i)),
                        ],
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The prototype's two made-up words of handwriting, drawn as far as [writing]
/// has got between [from] and [to].
class _Squiggle extends CustomPainter {
  _Squiggle({
    required this.writing,
    required this.from,
    required this.to,
    required this.other,
    required this.color,
  }) : super(repaint: writing);

  final Animation<double> writing;
  final double from;
  final double to;
  final bool other;
  final Color color;

  static Path _path(bool other) {
    final path = Path()
      ..moveTo(2, 10)
      ..relativeCubicTo(4, -7, 7, -6, 6, 0)
      ..relativeCubicTo(-1, 6, 4, 4, 7, -1)
      ..relativeCubicTo(3, -5, 6, -5, 5, 0)
      ..relativeCubicTo(-1, 5, 4, 4, 7, 0);
    return other
        ? (path
          ..relativeCubicTo(3, -4, 6, -7, 8, -1)
          ..relativeCubicTo(2, 6, 4, 3, 8, -1)
          ..relativeCubicTo(4, -4, 5, -1, 9, 0))
        : (path
          ..relativeCubicTo(3, -4, 5, -4, 6, 1)
          ..relativeCubicTo(1, 5, 6, 3, 9, -3)
          ..relativeCubicTo(3, -6, 6, 5, 11, 1));
  }

  @override
  void paint(Canvas canvas, Size size) {
    final t = ((writing.value - from) / (to - from)).clamp(0.0, 1.0);
    if (t == 0) return;
    final ink = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..strokeCap = StrokeCap.round
      ..color = color;
    for (final PathMetric m in _path(other).computeMetrics()) {
      canvas.drawPath(m.extractPath(0, m.length * t), ink);
    }
  }

  @override
  bool shouldRepaint(_Squiggle old) =>
      writing != old.writing || other != old.other || color != old.color;
}

/// A question that opens to its answer.
class _Question extends StatelessWidget {
  const _Question({
    required this.question,
    required this.answer,
    required this.open,
    required this.last,
    required this.onTap,
  });

  final String question;
  final String answer;
  final bool open;
  final bool last;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    final rule = BorderSide(color: colors.border);
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(top: rule, bottom: last ? rule : BorderSide.none),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          MergeSemantics(
            child: Semantics(
              button: true,
              expanded: open,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onTap,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 46),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          question,
                          style: introText(context,
                              size: 14,
                              color: colors.ink,
                              weight: FontWeight.w500),
                        ),
                      ),
                      ExcludeSemantics(
                        child: Text(
                          open ? '\u2212' : '+',
                          style: introText(context,
                              size: 19, weight: FontWeight.w300),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (open)
            Padding(
              padding: const EdgeInsets.only(bottom: 14),
              child: Text(answer, style: introText(context, size: 14)),
            ),
        ],
      ),
    );
  }
}
