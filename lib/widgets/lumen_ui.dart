import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/lumen_colors.dart';
import '../theme/lumen_text.dart';

// Lumen's design elements: the page, titles, buttons, cards, speaker labels,
// the microphone and the light. Every screen is built from these.

/// How things settle into place.
const lumenEase = Cubic(.22, .9, .28, 1);

/// The prototype's short-phone rule (`max-height: 740px`).
bool isShortPhone(BuildContext context) =>
    MediaQuery.sizeOf(context).height <= 740;

/// Bottom edge of the bar with Back and Skip: 66 on a phone without a notch,
/// as in the prototype, and clear of the status bar on the others.
double lumenBarBottom(BuildContext context) =>
    math.max(22, MediaQuery.paddingOf(context).top) + 44;

/// A screen's serif headline.
TextStyle lumenTitle(BuildContext context, {double size = 36}) =>
    LumenText.display(
      size: isShortPhone(context) ? size * .88 : size,
      height: 1.06,
      color: context.lumenColors.ink,
    ).copyWith(
      letterSpacing: size >= 50 ? -1.6 : -size / 45,
      leadingDistribution: TextLeadingDistribution.even,
    );

/// Inter as the scenes use it.
TextStyle lumenText(
  BuildContext context, {
  double size = 16,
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
TextStyle lumenSerif(
  BuildContext context, {
  required double size,
  required double height,
  required Color color,
}) =>
    LumenText.display(size: size, height: height, color: color).copyWith(
      letterSpacing: 0, // not Material's
      leadingDistribution: TextLeadingDistribution.even,
    );

/// Marks an item of a [LumenPage] that spans the whole width, past the 24 pt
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
class LumenPage extends StatelessWidget {
  const LumenPage({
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
      padding: EdgeInsets.only(top: safeTop ?? lumenBarBottom(context)),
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
class SpeakerLabel extends StatelessWidget {
  const SpeakerLabel.you({super.key, this.text = 'You', this.bottom = 9})
      : lumen = false;
  const SpeakerLabel.lumen({super.key, this.text = 'Lumen', this.bottom = 9})
      : lumen = true;

  final String text;
  final bool lumen;
  final double bottom;

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    return Padding(
      padding: EdgeInsets.only(bottom: bottom),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          LightDot(size: 6, color: lumen ? colors.sage : colors.amber),
          const SizedBox(width: 7),
          Text(
            text,
            style: lumenText(context,
                size: 13,
                height: 1,
                weight: FontWeight.w600,
                color: lumen ? colors.lumenLabel : colors.youLabel),
          ),
        ],
      ),
    );
  }
}

/// A filled dot: the light, a speaker, something on the map.
class LightDot extends StatelessWidget {
  const LightDot({super.key, this.size = 7, this.color});

  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) => Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: color ?? context.lumenColors.amber,
          shape: BoxShape.circle,
        ),
      );
}

/// A serif title that ends in the light instead of a full stop.
class DottedTitle extends StatelessWidget {
  const DottedTitle(this.text, {super.key, this.size = 34, this.maxLines});

  final String text;
  final double size;
  final int? maxLines;

  @override
  Widget build(BuildContext context) => Text.rich(
        TextSpan(children: [
          TextSpan(text: text),
          WidgetSpan(
            // Not `baseline`: a dot has none to give before it is laid out,
            // and a page that measures itself first would fail.
            alignment: PlaceholderAlignment.aboveBaseline,
            baseline: TextBaseline.alphabetic,
            child: Padding(
              padding: EdgeInsets.only(left: size * .09),
              child: LightDot(size: size * .2),
            ),
          ),
        ]),
        semanticsLabel: text,
        maxLines: maxLines,
        overflow: maxLines == null ? null : TextOverflow.ellipsis,
        style: lumenTitle(context, size: size),
      );
}

/// The hard shadow under a card (`0 7px 0 #E6E0D6`).
const lumenCardShadow = [
  BoxShadow(color: Color(0xFFE6E0D6), offset: Offset(0, 7)),
];

/// A card: rounded, hairline border, a hard shadow underneath.
class LumenCard extends StatelessWidget {
  const LumenCard({
    super.key,
    this.minHeight = 0,
    this.padding = const EdgeInsets.fromLTRB(22, 24, 22, 26),
    this.radius = 24,
    this.onTap,
    required this.child,
  });

  final double minHeight;
  final EdgeInsets padding;
  final double radius;
  final VoidCallback? onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    final shape = BorderRadius.circular(radius);
    return DecoratedBox(
      decoration:
          BoxDecoration(borderRadius: shape, boxShadow: lumenCardShadow),
      child: Material(
        color: colors.card,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: shape,
          side: BorderSide(color: colors.border),
        ),
        child: InkWell(
          onTap: onTap,
          child: Container(
            width: double.infinity,
            constraints: BoxConstraints(minHeight: minHeight),
            padding: padding,
            child: child,
          ),
        ),
      ),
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
      switchInCurve: lumenEase,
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
class Entrance extends InheritedWidget {
  const Entrance({
    super.key,
    required this.entrance,
    required super.child,
  });

  /// Long enough for the last [Rise] in any scene.
  static const duration = Duration(milliseconds: 1700);

  final Animation<double> entrance;

  @override
  bool updateShouldNotify(Entrance old) => entrance != old.entrance;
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
        context.dependOnInheritedWidgetOfExactType<Entrance>()?.entrance ??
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
    final total = Entrance.duration.inMilliseconds;
    return Interval(from / total, to / total, curve: lumenEase);
  }
}

/// How much a [LumenButton] asks to be pressed.
enum LumenButtonKind { dark, light, danger }

/// The wide rounded button. One dark one to a screen.
class LumenButton extends StatelessWidget {
  const LumenButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.busy = false,
    this.kind = LumenButtonKind.dark,
    this.icon,
    this.trailing,
  });

  final String label;

  /// Null while it cannot be pressed.
  final VoidCallback? onPressed;

  /// Its work is under way: a spinner for the label, and taps do nothing.
  final bool busy;
  final LumenButtonKind kind;
  final IconData? icon;
  final IconData? trailing;

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    final (fill, ink) = switch (kind) {
      LumenButtonKind.dark => (colors.ink, colors.paper),
      LumenButtonKind.light => (colors.card, colors.ink),
      LumenButtonKind.danger => (colors.destructive, Colors.white),
    };
    return Opacity(
      opacity: onPressed == null && !busy ? .45 : 1,
      child: Pressable(
        onPressed: busy ? null : onPressed,
        child: Container(
          constraints: const BoxConstraints(minHeight: 56),
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: fill,
            borderRadius: BorderRadius.circular(28),
            border: kind == LumenButtonKind.light
                ? Border.all(color: colors.border)
                : null,
          ),
          child: busy
              ? SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: ink,
                    semanticsLabel: '$label, working',
                  ),
                )
              : Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (icon != null) ...[
                      Icon(icon, size: 19, color: ink),
                      const SizedBox(width: 8),
                    ],
                    Flexible(
                      child: Text(
                        label,
                        textAlign: TextAlign.center,
                        style: lumenText(context,
                            size: 16,
                            height: 1.3,
                            color: ink,
                            weight: FontWeight.w500),
                      ),
                    ),
                    if (trailing != null) ...[
                      const SizedBox(width: 9),
                      Icon(trailing, size: 16, color: ink),
                    ],
                  ],
                ),
        ),
      ),
    );
  }
}

/// The quiet button under it.
class LumenLink extends StatelessWidget {
  const LumenLink({super.key, required this.label, required this.onPressed});

  final String label;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => Pressable(
        onPressed: onPressed,
        child: Container(
          constraints: const BoxConstraints(minHeight: 44, minWidth: 44),
          padding: const EdgeInsets.symmetric(horizontal: 8),
          alignment: Alignment.center,
          child: Text(
            label,
            textAlign: TextAlign.center,
            style: lumenText(context, size: 15, height: 1.3),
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
        // Its own node: with nothing to tap it would merge into the page.
        container: true,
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
            curve: lumenEase,
            child: widget.child,
          ),
        ),
      );
}

/// The chevron back to the scene before. It sits 14 pt from the left, in the
/// 44 pt bar that ends at [lumenBarBottom].
class LumenBack extends StatelessWidget {
  const LumenBack({super.key, required this.onPressed});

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

/// A page opened over another: Back (or Close), a serif title and what it
/// says, scrolling as one. [footer] stays at the bottom.
class LumenSubpage extends StatelessWidget {
  const LumenSubpage({
    super.key,
    required this.title,
    required this.children,
    this.leading,
    this.footer,
  });

  final String title;
  final List<Widget> children;

  /// Null leaves its place empty.
  final Widget? leading;
  final Widget? footer;

  @override
  Widget build(BuildContext context) => Scaffold(
        body: SafeArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.only(left: 12),
                child: SizedBox(
                  height: 48,
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: leading,
                  ),
                ),
              ),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(24, 8, 24, 28),
                  children: [
                    Semantics(
                      header: true,
                      child: Text(title, style: lumenTitle(context)),
                    ),
                    const SizedBox(height: 18),
                    ...children,
                  ],
                ),
              ),
              if (footer != null) footer!,
            ],
          ),
        ),
      );
}

/// The microphone: the light, at rest or listening. [left] draws the ring
/// that empties as time runs out (1 is full, 0 empty).
class LumenMic extends StatelessWidget {
  const LumenMic({
    super.key,
    this.size = 56,
    this.halo = 7,
    this.off = false,
    this.left,
  });

  final double size;
  final double halo;

  /// Grey: paused, or not allowed.
  final bool off;
  final double? left;

  static const offFill = Color(0xFFA89C8E);
  static const offHalo = Color(0xFFE9E3D9);

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    return CustomPaint(
      painter: left == null
          ? null
          : _RingPainter(left!.clamp(0.0, 1.0), colors.amber, colors.secondary),
      child: AnimatedContainer(
        duration: MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : const Duration(milliseconds: 200),
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: off ? offFill : colors.amber,
          shape: BoxShape.circle,
          boxShadow: [
            if (left == null)
              BoxShadow(
                  color: off ? offHalo : colors.amberSoft, spreadRadius: halo),
          ],
        ),
        child: Icon(off ? Icons.mic_off_rounded : Icons.mic_rounded,
            size: size * .45, color: Colors.white),
      ),
    );
  }
}

class _RingPainter extends CustomPainter {
  _RingPainter(this.left, this.color, this.track);
  final double left;
  final Color color;
  final Color track;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Rect.fromCircle(
        center: size.center(Offset.zero), radius: size.width / 2 + 10);
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3
      ..strokeCap = StrokeCap.round;
    canvas.drawArc(rect, 0, math.pi * 2, false, paint..color = track);
    if (left > 0) {
      canvas.drawArc(
          rect, -math.pi / 2, math.pi * 2 * left, false, paint..color = color);
    }
  }

  @override
  bool shouldRepaint(_RingPainter old) => old.left != left;
}

/// A bottom sheet in Lumen's shape.
Future<T?> showLumenSheet<T>(
  BuildContext context, {
  required WidgetBuilder builder,
}) =>
    showModalBottomSheet<T>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (context) => SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(24, 32, 24, 16),
          child: builder(context),
        ),
      ),
    );

/// The card at the bottom that holds the microphone, with what it is doing
/// written above it.
class DockCard extends StatelessWidget {
  const DockCard({
    super.key,
    required this.label,
    required this.child,
    this.gap = 13,
    this.minHeight = 128,
  });

  final Widget label;
  final Widget child;
  final double gap;
  final double minHeight;

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    return Container(
      width: double.infinity,
      constraints: BoxConstraints(minHeight: minHeight),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: colors.card,
        borderRadius: BorderRadius.circular(28),
        border: Border.all(color: colors.border),
        boxShadow: lumenCardShadow,
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        mainAxisSize: MainAxisSize.min,
        children: [
          DefaultTextStyle(
            style: lumenText(context,
                size: 13,
                height: 20 / 13,
                weight: FontWeight.w500,
                color: colors.youLabel),
            textAlign: TextAlign.center,
            child: label,
          ),
          SizedBox(height: gap),
          child,
        ],
      ),
    );
  }
}
