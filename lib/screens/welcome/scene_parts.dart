import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../../theme/lumen_colors.dart';
import '../../theme/lumen_text.dart';
import 'light.dart';

// What the introduction's scenes share: the page, the entrance, the words
// that appear one by one, and the two buttons.

/// The prototype's short-phone rule (`max-height: 740px`).
bool isShortPhone(BuildContext context) =>
    MediaQuery.sizeOf(context).height <= 740;

/// Bottom edge of the bar with Back and Skip: 66 on a phone without a notch,
/// as in the prototype, and clear of the status bar on the others.
double introBarBottom(BuildContext context) =>
    math.max(22, MediaQuery.paddingOf(context).top) + 44;

/// A scene's serif headline.
TextStyle introTitle(BuildContext context) => LumenText.display(
      size: isShortPhone(context) ? 32 : 37,
      height: 1.04,
      color: context.lumenColors.ink,
    ).copyWith(
      letterSpacing: -.8,
      leadingDistribution: TextLeadingDistribution.even,
    );

/// Inter as the scenes use it.
TextStyle introText(
  BuildContext context, {
  double size = 15,
  double height = 1.5,
  Color? color,
  FontWeight? weight,
}) =>
    TextStyle(
      fontFamily: LumenText.sansFontFamily,
      fontSize: size,
      height: height,
      fontWeight: weight,
      letterSpacing: 0, // not Material's
      leadingDistribution: TextLeadingDistribution.even,
      color: color ?? context.lumenColors.mutedForeground,
    );

/// The serif as the scenes use it below a headline: a fact's name, a line of
/// Lumen's.
TextStyle introSerif(
  BuildContext context, {
  required double size,
  required double height,
  required Color color,
}) =>
    LumenText.display(size: size, height: height, color: color).copyWith(
      letterSpacing: 0, // not Material's
      leadingDistribution: TextLeadingDistribution.even,
    );

/// The line under a headline: never wider than the prototype's 36 characters,
/// so it breaks where the prototype's does.
class IntroSub extends StatelessWidget {
  const IntroSub(this.text, {super.key, this.centered = false});

  final String text;
  final bool centered;

  /// `36ch` in Inter, in ems.
  static const _measure = 36 * .63;

  @override
  Widget build(BuildContext context) {
    final size = isShortPhone(context) ? 14.0 : 15.0;
    return Align(
      alignment: centered ? Alignment.topCenter : Alignment.topLeft,
      heightFactor: 1,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: MediaQuery.textScalerOf(context).scale(size) * _measure,
        ),
        child: Text(
          text,
          textAlign: centered ? TextAlign.center : null,
          style: introText(context, size: size),
        ),
      ),
    );
  }
}

/// Marks an item of a [ScenePage] that spans the whole width, past the 24 pt
/// margins, as the prototype's `margin: 0 -24px`.
class FullBleed extends StatelessWidget {
  const FullBleed({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => child;
}

/// A scene's page: [top] and [bottom] pushed apart, and scrolling as one when
/// they do not both fit. [safeTop] is where scrolling content is cut off;
/// [topPadding] is the space under it at rest.
///
/// A [middle] takes all the room between them, but never less than
/// [middleMin]. It spans the whole width, past the 24 pt margins.
class ScenePage extends StatelessWidget {
  const ScenePage({
    super.key,
    required this.top,
    required this.bottom,
    this.middle,
    this.middleMin = 150,
    this.safeTop,
    this.topPadding,
  });

  final List<Widget> top;
  final List<Widget> bottom;
  final Widget? middle;
  final double middleMin;
  final double? safeTop;
  final double? topPadding;

  @override
  Widget build(BuildContext context) {
    final short = isShortPhone(context);
    final padding = EdgeInsets.fromLTRB(
      0,
      topPadding ?? (short ? 0 : 12),
      0,
      // The prototype's, on every phone: it clears the home indicator, which
      // is drawn within 13 pt of the edge.
      short ? 16 : 26,
    );
    Widget group(List<Widget> children) => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final c in children)
              c is FullBleed
                  ? c
                  : Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 24),
                      child: c,
                    ),
          ],
        );
    final content = middle == null
        ? Column(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [group(top), group(bottom)],
          )
        // Intrinsic height lets the middle take what the rest leaves.
        : IntrinsicHeight(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                group(top),
                Expanded(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(minHeight: middleMin),
                    child: middle,
                  ),
                ),
                group(bottom),
              ],
            ),
          );
    return Padding(
      padding: EdgeInsets.only(top: safeTop ?? introBarBottom(context)),
      child: LayoutBuilder(
        builder: (context, box) => SingleChildScrollView(
          padding: padding,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: math.max(0, box.maxHeight - padding.vertical),
            ),
            child: content,
          ),
        ),
      ),
    );
  }
}

/// "You" or "Lumen" with its colour dot, above what was said.
class WhoLabel extends StatelessWidget {
  const WhoLabel({
    super.key,
    required this.label,
    required this.dot,
    required this.color,
    this.visible = true,
    this.fade = Duration.zero,
    this.bottom = 9,
  });

  final String label;
  final Color dot;
  final Color color;
  final bool visible;
  final Duration fade;
  final double bottom;

  @override
  Widget build(BuildContext context) => AnimatedOpacity(
        opacity: visible ? 1 : 0,
        duration: fade,
        child: Padding(
          padding: EdgeInsets.only(bottom: bottom),
          child: Row(
            children: [
              Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(color: dot, shape: BoxShape.circle),
              ),
              const SizedBox(width: 7),
              Text(label,
                  style: introText(context,
                      size: 12,
                      height: 1,
                      weight: FontWeight.w600,
                      color: color)),
            ],
          ),
        ),
      );
}

/// A card with the prototype's hard shadow underneath, as the fact and the
/// opening line sit in.
class ShadowCard extends StatelessWidget {
  const ShadowCard({
    super.key,
    required this.minHeight,
    required this.padding,
    required this.child,
  });

  /// The prototype's `box-shadow: 0 6px 0 #E6E0D6`.
  static const shadow = Color(0xFFE6E0D6);

  final double minHeight;
  final EdgeInsets padding;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    return Container(
      constraints: BoxConstraints(minHeight: minHeight),
      padding: padding,
      decoration: BoxDecoration(
        color: colors.card,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: colors.border),
        boxShadow: const [BoxShadow(color: shadow, offset: Offset(0, 6))],
      ),
      child: child,
    );
  }
}

/// A change cross-fades: the new thing rises 8 pt into place as the old one
/// fades out, so the card is never empty. Give each thing shown its own [id].
class SwapIn extends StatelessWidget {
  const SwapIn({super.key, required this.id, required this.child});

  final Object id;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final current = ValueKey(id);
    return AnimatedSwitcher(
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 450),
      switchInCurve: introEase,
      switchOutCurve: Curves.linear,
      // The card is as tall as what is arriving, from the first frame; what
      // is leaving lies over it, silent, and takes no touches.
      layoutBuilder: (shown, earlier) => Stack(
        alignment: Alignment.topLeft,
        clipBehavior: Clip.hardEdge,
        children: [
          for (final c in earlier)
            Positioned(
              key: c.key,
              left: 0,
              right: 0,
              top: 0,
              child: ExcludeSemantics(child: IgnorePointer(child: c)),
            ),
          if (shown != null) SizedBox(width: double.infinity, child: shown),
        ],
      ),
      transitionBuilder: (child, animation) => FadeTransition(
        opacity: animation,
        // What arrives is read from the first frame, though still clear.
        alwaysIncludeSemantics: true,
        child: child.key == current
            ? AnimatedBuilder(
                animation: animation,
                builder: (_, c) => Transform.translate(
                    offset: Offset(0, 8 * (1 - animation.value)), child: c),
                child: child,
              )
            : child,
      ),
      child: KeyedSubtree(key: current, child: child),
    );
  }
}

/// Hands a scene's entrance to the [Rise]s in it.
class SceneEntrance extends InheritedWidget {
  const SceneEntrance({
    super.key,
    required this.entrance,
    required super.child,
  });

  /// Long enough for the last [Rise] in any scene.
  static const duration = Duration(milliseconds: 1700);

  final Animation<double> entrance;

  @override
  bool updateShouldNotify(SceneEntrance old) => entrance != old.entrance;
}

/// Fades in and rises 24 px as its scene enters, each [order] a little after
/// the one before. Outside a scene it is simply there.
class Rise extends StatelessWidget {
  const Rise({super.key, this.order = 0, required this.child})
      : assert(order >= 0 && order <= 9);

  final int order;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final entrance =
        context.dependOnInheritedWidgetOfExactType<SceneEntrance>()?.entrance ??
            kAlwaysCompleteAnimation;
    final start = 140 + 85 * order;
    Animation<double> over(int ms) =>
        entrance.drive(CurveTween(curve: _between(start, start + ms)));
    final rise = over(750);
    return FadeTransition(
      opacity: over(600),
      child: AnimatedBuilder(
        animation: rise,
        builder: (_, child) => Transform.translate(
          offset: Offset(0, 24 * (1 - rise.value)),
          child: child,
        ),
        child: child,
      ),
    );
  }

  static Interval _between(int from, int to) {
    final total = SceneEntrance.duration.inMilliseconds;
    return Interval(from / total, to / total, curve: introEase);
  }
}

/// Text whose words come into focus one by one: the first [shown] are there.
/// Always read out whole.
class SpokenWords extends StatelessWidget {
  const SpokenWords({
    super.key,
    required this.text,
    required this.shown,
    required this.style,
    this.fade = const Duration(milliseconds: 500),
  });

  final String text;
  final int shown;
  final TextStyle style;
  final Duration fade;

  @override
  Widget build(BuildContext context) {
    final words = text.split(' ');
    final space = TextPainter(
      text: TextSpan(text: ' ', style: style),
      textScaler: MediaQuery.textScalerOf(context),
      textDirection: TextDirection.ltr,
    )..layout();
    // Each word's width is rounded up to a whole point, half a point on
    // average; taken off the space, lines break where plain text's would.
    final gap = math.max(0.0, space.width - .5);
    space.dispose();
    return Semantics(
      label: text,
      excludeSemantics: true,
      child: Wrap(
        spacing: gap,
        children: [
          for (final (i, word) in words.indexed)
            TweenAnimationBuilder<double>(
              tween: Tween(end: i < shown ? 1 : 0),
              duration: MediaQuery.disableAnimationsOf(context)
                  ? Duration.zero
                  : fade,
              curve: Curves.ease,
              builder: (_, v, child) => Opacity(
                opacity: v,
                child: ImageFiltered(
                  enabled: v > 0 && v < 1,
                  imageFilter: ImageFilter.blur(
                    sigmaX: 3 * (1 - v),
                    sigmaY: 3 * (1 - v),
                    tileMode: TileMode.decal,
                  ),
                  child: child,
                ),
              ),
              child: Text(word, style: style),
            ),
        ],
      ),
    );
  }
}

/// The scene's one dark button.
class IntroButton extends StatelessWidget {
  const IntroButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.busy = false,
  });

  final String label;
  final VoidCallback onPressed;

  /// Its work is under way: a spinner for the label, and taps do nothing.
  final bool busy;

  @override
  Widget build(BuildContext context) => Pressable(
        onPressed: busy ? null : onPressed,
        child: Container(
          constraints: const BoxConstraints(minHeight: 58),
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: context.lumenColors.ink,
            borderRadius: BorderRadius.circular(29),
          ),
          child: busy
              ? SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: context.lumenColors.paper,
                    semanticsLabel: '$label, working',
                  ),
                )
              : Text(
                  label,
                  textAlign: TextAlign.center,
                  style: introText(context,
                      color: context.lumenColors.paper,
                      weight: FontWeight.w500),
                ),
        ),
      );
}

/// The quiet button under it.
class IntroTextButton extends StatelessWidget {
  const IntroTextButton({
    super.key,
    required this.label,
    required this.onPressed,
  });

  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => Pressable(
        onPressed: onPressed,
        child: Container(
          constraints: const BoxConstraints(minHeight: 44, minWidth: 44),
          alignment: Alignment.center,
          child: Text(
            label,
            textAlign: TextAlign.center,
            style: introText(context, size: 14),
          ),
        ),
      );
}

/// Gives a little under the finger, as the prototype's buttons do.
class Pressable extends StatefulWidget {
  const Pressable({
    super.key,
    required this.onPressed,
    required this.child,
    this.selected,
  });

  /// Null while it cannot be pressed.
  final VoidCallback? onPressed;
  final Widget child;

  /// For a choice among several: whether this one is picked.
  final bool? selected;

  @override
  State<Pressable> createState() => _PressableState();
}

class _PressableState extends State<Pressable> {
  bool _down = false;
  void _press(bool down) => setState(() => _down = down);

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        enabled: widget.onPressed == null ? false : null,
        selected: widget.selected,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onPressed,
          onTapDown: widget.onPressed == null ? null : (_) => _press(true),
          onTapUp: widget.onPressed == null ? null : (_) => _press(false),
          onTapCancel: widget.onPressed == null ? null : () => _press(false),
          child: AnimatedScale(
            scale: _down ? .975 : 1,
            duration: MediaQuery.disableAnimationsOf(context)
                ? Duration.zero
                : const Duration(milliseconds: 200),
            curve: introEase,
            child: widget.child,
          ),
        ),
      );
}

/// The chevron back to the scene before. It sits 14 pt from the left, in the
/// 44 pt bar that ends at [introBarBottom].
class IntroBack extends StatelessWidget {
  const IntroBack({super.key, required this.onPressed});

  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        label: 'Back',
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onPressed,
          child: SizedBox.square(
            dimension: 44,
            child: Center(
              child: CustomPaint(
                size: const Size(11, 18),
                painter: _Chevron(context.lumenColors.mutedForeground),
              ),
            ),
          ),
        ),
      );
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
