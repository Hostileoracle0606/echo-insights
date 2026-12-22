import 'dart:ui' show lerpDouble;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../theme/lumen_colors.dart';

/// The introduction's one easing, from the prototype's `--ease`.
const introEase = Cubic(.22, .9, .28, 1);

/// What the light stands for in a scene.
enum LightLook {
  /// Just the dot.
  plain,

  /// A microphone in a soft halo.
  mic,

  /// The middle of the memory map: the soft halo, no microphone.
  core,

  /// The sun on its arc: a wide glow.
  sun,

  /// Off the record: the light is out.
  hollow,
}

/// An empty box marking where the light rests in [scene]. The [LightStage]
/// above it paints the light there; the box itself is neither seen nor
/// touched, so a control wraps it.
///
/// The light always sits exactly on its anchor: to move it within a scene,
/// move (or animate) the anchor. Only a change of scene, [look] or [size]
/// eases.
class LightAnchor extends StatelessWidget {
  const LightAnchor({
    super.key,
    required this.scene,
    required this.size,
    this.look = LightLook.plain,
    this.pulsing = false,
    this.speaking = false,
  });

  final int scene;

  /// The light's diameter here.
  final double size;
  final LightLook look;

  /// A slow ring now and then: "touch me".
  final bool pulsing;

  /// Quick rings: Lumen or the person is talking. Wins over [pulsing].
  final bool speaking;

  @override
  Widget build(BuildContext context) => _Rest(
        key: context
            .dependOnInheritedWidgetOfExactType<_LightScope>()
            ?.stage
            ._keyFor(scene),
        anchor: this,
      );
}

class _Rest extends StatelessWidget {
  const _Rest({super.key, required this.anchor});
  final LightAnchor anchor;

  @override
  Widget build(BuildContext context) => SizedBox.square(dimension: anchor.size);
}

class _LightScope extends InheritedWidget {
  const _LightScope({required this.stage, required super.child});
  final LightStageState stage;

  @override
  bool updateShouldNotify(_LightScope old) => stage != old.stage;
}

/// Paints the one light over [child], resting on the [LightAnchor] of the
/// active [scene]. When the scene changes it glides from wherever it is to
/// the new anchor; under reduced motion it jumps and never pulses.
class LightStage extends StatefulWidget {
  const LightStage({
    super.key,
    required this.scene,
    this.clipTop = 0,
    required this.child,
  });

  final int scene;

  /// Where the scene's scroll viewport starts: nothing of the light is painted
  /// above it, so it goes out of sight with what it rests on.
  final double clipTop;
  final Widget child;

  @override
  State<LightStage> createState() => LightStageState();
}

class LightStageState extends State<LightStage> with TickerProviderStateMixin {
  static const _glideTime = Duration(milliseconds: 850);

  final _keys = <int, GlobalKey>{};
  GlobalKey _keyFor(int scene) =>
      _keys.putIfAbsent(scene, () => GlobalKey(debugLabel: 'light $scene'));

  late final AnimationController _glide =
      AnimationController(vsync: this, duration: _glideTime, value: 1);
  late final Ticker _ringTicker =
      createTicker((elapsed) => _ringTime.value = elapsed);
  final _ringTime = ValueNotifier(Duration.zero);
  final _moved = _Poke();
  late final Listenable _repaint =
      Listenable.merge([_glide, _ringTime, _moved]);

  /// The scene the light belongs to; behind [LightStage.scene] until the new
  /// anchor has been laid out. Null until the first anchor is found.
  int? _scene;
  _Shape _from = _Shape.none;
  _Shape _to = _Shape.none;

  /// How far from its anchor the glide began. It shrinks to nothing, so the
  /// light lands on the anchor even if that moves meanwhile.
  Offset _away = Offset.zero;

  /// Where the light was last painted, for a glide away from a scene that is
  /// already gone.
  Offset _center = Offset.zero;
  _Rings _rings = _Rings.none;
  bool _still = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback(_afterFrame);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _still = MediaQuery.disableAnimationsOf(context);
  }

  @override
  void dispose() {
    _glide.dispose();
    _ringTicker.dispose();
    _ringTime.dispose();
    _moved.dispose();
    super.dispose();
  }

  /// Nothing moves without a frame, so a look after each one is enough to
  /// notice a new or moved anchor. This never asks for a frame itself.
  void _afterFrame(Duration _) {
    if (!mounted) return;
    _settle();
    WidgetsBinding.instance.addPostFrameCallback(_afterFrame);
  }

  LightAnchor? _anchorOf(int scene) =>
      (_keys[scene]?.currentWidget as _Rest?)?.anchor;

  Offset? _restOf(int? scene) {
    // An anchor taken out this frame is still registered until the frame
    // ends, and `findRenderObject` refuses it; its box is already detached.
    final box =
        (_keys[scene]?.currentContext as Element?)?.renderObject as RenderBox?;
    final stage = context.findRenderObject() as RenderBox?;
    if (box == null || stage == null || !box.attached || !box.hasSize) {
      return null;
    }
    return box.localToGlobal(box.size.center(Offset.zero), ancestor: stage);
  }

  void _settle() {
    final anchor = _anchorOf(widget.scene);
    final rest = _restOf(widget.scene);
    if (anchor == null || rest == null) return;

    final to = _Shape.of(anchor, context.lumenColors);
    final newScene = _scene != widget.scene;
    if (newScene || to != _to) {
      final from = _shape;
      if (_scene == null) {
        // The first light grows where it stands.
        _from = to.sized(0);
        _away = Offset.zero;
      } else {
        _from = from;
        _away = newScene ? _center - rest : _away * (1 - _eased);
      }
      _scene = widget.scene;
      _to = to;
      if (_still) {
        _glide.value = 1;
      } else {
        _glide.forward(from: 0);
      }
      _moved.poke();
    } else if (_currentCenter != _center) {
      _moved.poke();
    }

    final rings = _still
        ? _Rings.none
        : anchor.speaking
            ? _Rings.speaking
            : anchor.pulsing
                ? _Rings.pulsing
                : _Rings.none;
    if (newScene || rings != _rings) {
      _rings = rings;
      _ringTicker.stop();
      _ringTime.value = Duration.zero;
      if (rings != _Rings.none) _ringTicker.start();
    }
    if (_still && _glide.isAnimating) _glide.value = 1;
  }

  double get _eased => introEase.transform(_glide.value);
  _Shape get _shape => _Shape.lerp(_from, _to, _glide.value * 850);
  Offset get _currentCenter {
    final rest = _restOf(_scene);
    return rest == null ? _center : rest + _away * (1 - _eased);
  }

  /// The light's disc as it stands now, in the stage's coordinates.
  @visibleForTesting
  Rect get light =>
      Rect.fromCircle(center: _currentCenter, radius: _shape.size / 2);

  /// The centre of the light in the last painted frame.
  @visibleForTesting
  Offset get painted => _center;

  void _paint(Canvas canvas, Size size) {
    if (_scene == null) return;
    // Layout is done, so this reads where the anchor is in this very frame.
    final c = _center = _currentCenter;
    final s = _shape;
    final r = s.size / 2;
    if (r <= 0) return;
    final colors = context.lumenColors;
    final paint = Paint();
    canvas.clipRect(Rect.fromLTRB(0, widget.clipTop, size.width, size.height));

    if (s.sun > 0) {
      canvas.drawCircle(
        c,
        r + 20 * s.sun,
        Paint()
          ..color = colors.amber.withValues(alpha: .22 * s.sun)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 23),
      );
      paint.color = colors.amber.withValues(alpha: .18 * s.sun);
      canvas.drawCircle(c, r + 9 * s.sun, paint);
    }
    if (s.halo > 0) {
      paint.color = colors.amberSoft.withValues(alpha: s.halo);
      canvas.drawCircle(c, r + 7 * s.halo, paint);
    }
    _paintRings(canvas, c, r, colors.amber);
    paint.color = s.fill;
    canvas.drawCircle(c, r, paint);
    if (s.mic > 0) _paintMic(canvas, c, s.size * .42, s.mic);
  }

  void _paintRings(Canvas canvas, Offset c, double r, Color amber) {
    if (_rings == _Rings.none) return;
    final speaking = _rings == _Rings.speaking;
    // A small light needs wider rings to be noticed.
    final small = _to.size < 30;
    final reach = speaking ? (small ? 4.5 : 1.8) : (small ? 3.0 : 1.55);
    final period = speaking ? 1500 : 2800;
    final now = _ringTime.value.inMicroseconds / 1000;
    for (final delay in speaking ? const [0, 500] : const [1000]) {
      if (now < delay) continue;
      final t = Curves.easeOut.transform((now - delay) % period / period);
      final scale = lerpDouble(1, reach, t)!;
      final width = 2 * scale;
      canvas.drawCircle(
        c,
        r * scale - width / 2,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = width
          ..color = amber.withValues(alpha: .65 * (1 - t)),
      );
    }
  }

  /// The prototype's microphone, drawn on its 24-unit grid.
  void _paintMic(Canvas canvas, Offset c, double width, double alpha) {
    final white = Colors.white.withValues(alpha: alpha);
    canvas
      ..save()
      ..translate(c.dx - width / 2, c.dy - width / 2)
      ..scale(width / 24)
      ..drawRRect(
        RRect.fromLTRBR(8.5, 2, 15.5, 15, const Radius.circular(3.5)),
        Paint()..color = white,
      )
      ..drawPath(
        Path()
          ..moveTo(18.5, 11.5)
          ..arcToPoint(const Offset(5.5, 11.5),
              radius: const Radius.circular(6.5))
          ..moveTo(12, 18)
          ..lineTo(12, 21.5),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..strokeCap = StrokeCap.round
          ..color = white,
      )
      ..restore();
  }

  @override
  Widget build(BuildContext context) => _LightScope(
        stage: this,
        // A drag or a scroll may move the anchor: repaint in the same frame,
        // so the light never trails it.
        child: Listener(
          onPointerMove: (_) => _moved.poke(),
          child: NotificationListener<ScrollNotification>(
            onNotification: (_) {
              _moved.poke();
              return false;
            },
            child: Stack(
              fit: StackFit.passthrough,
              children: [
                widget.child,
                Positioned.fill(
                  child: IgnorePointer(
                    child: RepaintBoundary(
                      child: CustomPaint(
                          painter: _LightPainter(this, widget.clipTop)),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
}

enum _Rings { none, pulsing, speaking }

class _Poke extends ChangeNotifier {
  void poke() => notifyListeners();
}

class _LightPainter extends CustomPainter {
  _LightPainter(this.stage, this.clipTop) : super(repaint: stage._repaint);
  final LightStageState stage;
  final double clipTop;

  @override
  void paint(Canvas canvas, Size size) => stage._paint(canvas, size);

  @override
  bool shouldRepaint(_LightPainter old) =>
      stage != old.stage || clipTop != old.clipTop;
}

/// Everything about the light but its place. [halo], [sun] and [mic] go from
/// 0 to 1.
@immutable
class _Shape {
  const _Shape(this.size, this.fill, this.halo, this.sun, this.mic);

  factory _Shape.of(LightAnchor a, LumenColors colors) => _Shape(
        a.size,
        a.look == LightLook.hollow ? colors.card : colors.amber,
        a.look == LightLook.mic || a.look == LightLook.core ? 1 : 0,
        a.look == LightLook.sun ? 1 : 0,
        a.look == LightLook.mic ? 1 : 0,
      );

  static const none = _Shape(0, Color(0x00000000), 0, 0, 0);

  final double size;
  final Color fill;
  final double halo;
  final double sun;
  final double mic;

  _Shape sized(double size) => _Shape(size, fill, halo, sun, mic);

  /// Part-way through a change, [ms] after it began. Each part has the
  /// prototype's own duration.
  static _Shape lerp(_Shape a, _Shape b, double ms) {
    double at(double duration, [Curve curve = Curves.ease]) =>
        curve.transform((ms / duration).clamp(0.0, 1.0));
    final glow = at(500);
    return _Shape(
      lerpDouble(a.size, b.size, at(700, introEase))!,
      Color.lerp(a.fill, b.fill, at(400))!,
      lerpDouble(a.halo, b.halo, glow)!,
      lerpDouble(a.sun, b.sun, glow)!,
      lerpDouble(a.mic, b.mic, at(300))!,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is _Shape &&
      size == other.size &&
      fill == other.fill &&
      halo == other.halo &&
      sun == other.sun &&
      mic == other.mic;

  @override
  int get hashCode => Object.hash(size, fill, halo, sun, mic);
}
