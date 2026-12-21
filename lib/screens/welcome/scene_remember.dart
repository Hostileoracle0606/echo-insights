import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../logic/intro_stories.dart';
import '../../theme/lumen_colors.dart';
import '../../theme/lumen_text.dart';
import '../../widgets/node_glyph.dart';
import 'light.dart';
import 'scene_parts.dart';

/// Scene two: the four things Lumen picked out, each on a line from the light
/// in the middle. Tap one for what Lumen knows, or pull it around.
class RememberScene extends StatefulWidget {
  const RememberScene({super.key, required this.state, required this.onNext});

  final IntroState state;
  final VoidCallback onNext;

  @override
  State<RememberScene> createState() => _RememberSceneState();
}

class _RememberSceneState extends State<RememberScene>
    with SingleTickerProviderStateMixin {
  late final _MapModel _map = _MapModel(widget.state.story.facts.length);
  late final Ticker _ticker = createTicker(_onTick);

  int _selected = 0;
  bool _still = false;
  double _lastMs = 0;
  double _owed = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _still = MediaQuery.disableAnimationsOf(context);
    _map.still = _still;
    if (_still) {
      // Nodes sit at their places, all there; nothing runs.
      _ticker.stop();
      _map.go.fillRange(0, _map.count, true);
      _map.snapHome();
    } else if (!_ticker.isActive) {
      _lastMs = 0;
      _owed = 0;
      _ticker.start();
    }
  }

  @override
  void dispose() {
    _ticker.dispose();
    _map.dispose();
    super.dispose();
  }

  void _onTick(Duration elapsed) {
    final ms = elapsed.inMicroseconds / 1000;
    var appeared = false;
    for (var i = 0; i < _map.count; i++) {
      // Each node appears 170 ms after the one before, from 500 ms.
      if (!_map.go[i] && ms >= 500 + 170.0 * i) {
        _map.go[i] = true;
        appeared = true;
      }
    }
    _owed += ms - _lastMs;
    _lastMs = ms;
    // The prototype steps once a frame at 60 Hz; this steps by time.
    var steps = 0;
    while (_owed >= _MapModel.frame && steps < 6) {
      _map.step(ms);
      _owed -= _MapModel.frame;
      steps++;
    }
    if (_owed >= _MapModel.frame) _owed = 0;
    // What is drawn lies between the last two steps, so a 120 Hz screen
    // moves on every frame, not on every other one.
    _map.alpha = _owed / _MapModel.frame;
    _map.changed();
    if (appeared) setState(() {});
  }

  void _show(int i) {
    if (i != _selected) setState(() => _selected = i);
  }

  @override
  Widget build(BuildContext context) {
    final short = isShortPhone(context);
    final colors = context.lumenColors;
    // The prototype breaks the headline in two; with larger text it wraps.
    final plainText = MediaQuery.textScalerOf(context).scale(10) <= 10;
    return ListenableBuilder(
      listenable: widget.state,
      builder: (context, _) {
        final facts = widget.state.story.facts;
        final fact = facts[_selected];
        final dot = colorForEntityType(fact.type);
        return ScenePage(
          top: [
            Rise(
              child: Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Text(
                  plainText
                      ? 'It remembers who\nand what matters.'
                      : 'It remembers who and what matters.',
                  style: introTitle(context),
                ),
              ),
            ),
            Rise(
              order: 1,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 330),
                child: Text(
                  'All of this came from what you just said. '
                  'Tap one, or pull it around.',
                  style: introText(context, size: short ? 14 : 15),
                ),
              ),
            ),
          ],
          // With large text the nodes are wide and need a row each.
          middleMin: plainText ? 150 : 250,
          middle: Padding(
            padding: const EdgeInsets.only(top: 4),
            child: _MemoryMap(
              key: const Key('memoryMap'),
              model: _map,
              state: widget.state,
              selected: _selected,
              still: _still,
              onShow: _show,
            ),
          ),
          bottom: [
            Rise(
              order: 4,
              child: Padding(
                padding: EdgeInsets.only(bottom: short ? 14 : 18),
                child: Semantics(
                  liveRegion: true,
                  child: ShadowCard(
                    key: const Key('factCard'),
                    minHeight: short ? 92 : 106,
                    padding: const EdgeInsets.fromLTRB(17, 15, 17, 16),
                    child: SwapIn(
                      id: _selected,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Padding(
                            padding: const EdgeInsets.only(bottom: 5),
                            child: Row(
                              children: [
                                Container(
                                  width: 9,
                                  height: 9,
                                  decoration: BoxDecoration(
                                      color: dot, shape: BoxShape.circle),
                                ),
                                const SizedBox(width: 9),
                                Expanded(
                                  child: Text(
                                    fact.name,
                                    style: LumenText.display(
                                      size: 21,
                                      height: 1.2,
                                      color: colors.ink,
                                    ).copyWith(
                                        leadingDistribution:
                                            TextLeadingDistribution.even),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          Text(
                            widget.state.factText(_selected),
                            style: introText(context, size: 14),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            Rise(
              order: 5,
              child: IntroButton(
                key: const Key('welcomeNext'),
                label: 'Then what?',
                onPressed: widget.onNext,
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Where the nodes are, and how they move. The prototype's spring: each frame
/// at 60 Hz the pull is 0.045 of the distance and the speed keeps 0.8.
class _MapModel extends ChangeNotifier {
  _MapModel(this.count)
      : x = List.filled(count, 0),
        y = List.filled(count, 0),
        px = List.filled(count, 0),
        py = List.filled(count, 0),
        moves = List.generate(count, (_) => []),
        vx = List.filled(count, 0),
        vy = List.filled(count, 0),
        w = List.filled(count, 100),
        h = List.filled(count, 44),
        go = List.filled(count, false),
        drag = List.filled(count, false),
        finger = List.filled(count, null);

  /// One step of the spring: a frame at 60 Hz.
  static const frame = 1000 / 60;
  static const _pull = .045;
  static const _keep = .8;

  /// Where each node rests as fractions of the map: left, top.
  static const _at = [
    Offset(.27, .2),
    Offset(.75, .27),
    Offset(.25, .77),
    Offset(.74, .8),
  ];

  final int count;
  final List<double> x, y, vx, vy, w, h;

  /// Where each node was a step ago; [alpha] of the way from there to
  /// [x], [y] is what is drawn.
  final List<double> px, py;
  double alpha = 1;

  /// Recent finger movements of each node: time in ms, and how far.
  final List<List<(double, Offset)>> moves;

  double drawX(int i) => px[i] + (x[i] - px[i]) * alpha;
  double drawY(int i) => py[i] + (y[i] - py[i]) * alpha;
  final List<bool> go;
  final List<bool> drag;

  /// The pointer holding each node, if any.
  final List<int?> finger;
  Size? size;
  bool still = false;
  double _time = 0;

  Offset get core => Offset(size!.width / 2, size!.height * .48);

  void changed() => notifyListeners();

  Offset _clamped(int i, Offset p) {
    final s = size!;
    final hw = w[i] / 2, hh = h[i] / 2;
    return Offset(
      p.dx.clamp(math.min(hw + 8, s.width / 2),
          math.max(s.width - hw - 8, s.width / 2)),
      p.dy.clamp(math.min(hh + 2, s.height / 2),
          math.max(s.height - hh - 4, s.height / 2)),
    );
  }

  /// Where each node rests: its place, kept inside the map and, where text
  /// is large, pushed apart so no node covers another.
  List<Offset> rests() {
    final s = size!;
    final p = [
      for (var i = 0; i < count; i++)
        _clamped(
            i,
            Offset(_at[i % _at.length].dx * s.width,
                _at[i % _at.length].dy * s.height)),
    ];
    const gap = 10.0;
    for (var pass = 0; pass < 24; pass++) {
      var moved = false;
      for (var i = 0; i < count; i++) {
        for (var j = i + 1; j < count; j++) {
          final dx = (p[i].dx - p[j].dx).abs();
          final dy = p[i].dy - p[j].dy;
          final reachX = (w[i] + w[j]) / 2 + gap;
          final reachY = (h[i] + h[j]) / 2 + gap;
          if (dx >= reachX || dy.abs() >= reachY) continue;
          final push = (reachY - dy.abs()) / 2 + .5;
          final dir = dy == 0 ? -1.0 : dy.sign;
          p[i] = _clamped(i, p[i] + Offset(0, dir * push));
          p[j] = _clamped(j, p[j] - Offset(0, dir * push));
          moved = true;
        }
      }
      if (!moved) break;
    }
    return p;
  }

  void snapHome() {
    if (size == null) return;
    final r = rests();
    for (var i = 0; i < count; i++) {
      if (drag[i]) continue;
      x[i] = px[i] = r[i].dx;
      y[i] = py[i] = r[i].dy;
      vx[i] = vy[i] = 0;
    }
  }

  /// Called with the map's size and its nodes' sizes whenever they are laid
  /// out.
  void layout(Size s, List<Size> sizes) {
    final first = size == null;
    size = s;
    for (var i = 0; i < count; i++) {
      w[i] = sizes[i].width;
      h[i] = sizes[i].height;
    }
    if (first) {
      final c = core;
      for (var i = 0; i < count; i++) {
        x[i] = px[i] = c.dx;
        y[i] = py[i] = c.dy;
      }
      if (still) snapHome();
    }
    for (var i = 0; i < count; i++) {
      final p = _clamped(i, Offset(x[i], y[i]));
      x[i] = p.dx;
      y[i] = p.dy;
    }
  }

  /// One frame of the spring. [ms] is the time since the scene began, which
  /// makes the nodes drift a little.
  void step(double ms) {
    if (size == null) return;
    _time = ms;
    final r = rests();
    for (var i = 0; i < count; i++) {
      px[i] = x[i];
      py[i] = y[i];
      if (drag[i] || !go[i]) continue;
      final fx = r[i].dx + math.sin(_time / 1500 + i * 1.7) * 4;
      final fy = r[i].dy + math.cos(_time / 1800 + i * 1.7) * 4;
      vx[i] = (vx[i] + (fx - x[i]) * _pull) * _keep;
      vy[i] = (vy[i] + (fy - y[i]) * _pull) * _keep;
      final p = _clamped(i, Offset(x[i] + vx[i], y[i] + vy[i]));
      x[i] = p.dx;
      y[i] = p.dy;
    }
  }

  /// How long of the finger's movement counts as its speed on letting go.
  static const _flick = 50.0;

  void dragBy(int i, Offset d, double ms) {
    final p = _clamped(i, Offset(x[i] + d.dx, y[i] + d.dy));
    x[i] = px[i] = p.dx;
    y[i] = py[i] = p.dy;
    moves[i]
      ..removeWhere((m) => m.$1 < ms - _flick)
      ..add((ms, d));
    changed();
  }

  /// Let go at [ms]: the node carries on at the speed of the last 50 ms of
  /// movement, none if the finger had rested.
  void release(int i, double ms) {
    drag[i] = false;
    var dx = 0.0, dy = 0.0;
    for (final (t, d) in moves[i]) {
      if (t >= ms - _flick) {
        dx += d.dx;
        dy += d.dy;
      }
    }
    moves[i].clear();
    vx[i] = dx * frame / _flick;
    vy[i] = dy * frame / _flick;
    if (still) {
      snapHome();
      changed();
    }
  }
}

/// The light in the middle, the lines from it, and the nodes.
class _MemoryMap extends StatelessWidget {
  const _MemoryMap({
    super.key,
    required this.model,
    required this.state,
    required this.selected,
    required this.still,
    required this.onShow,
  });

  final _MapModel model;
  final IntroState state;
  final int selected;
  final bool still;
  final ValueChanged<int> onShow;

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    final facts = state.story.facts;
    // The one selected is drawn last, above the rest.
    final order = [
      for (var i = 0; i < facts.length; i++)
        if (i != selected) i,
      selected,
    ];
    // Only positioned children: the page can ask for this map's intrinsic
    // height without laying out what is inside.
    return Stack(
      children: [
        Positioned.fill(
          child: LayoutBuilder(
            builder: (context, box) {
              final c = Offset(box.maxWidth / 2, box.maxHeight * .48);
              return Stack(
                clipBehavior: Clip.none,
                children: [
                  Positioned.fill(
                    child: CustomPaint(painter: _Wires(model, c)),
                  ),
                  Positioned(
                    left: c.dx - 12,
                    top: c.dy - 12,
                    child: const LightAnchor(
                        scene: 2, size: 24, look: LightLook.core),
                  ),
                  Positioned(
                    left: c.dx - 40,
                    width: 80,
                    top: c.dy + 18,
                    child: ExcludeSemantics(
                      child: Text(
                        'You',
                        textAlign: TextAlign.center,
                        style: introText(context, size: 12, height: 1.5),
                      ),
                    ),
                  ),
                  Positioned.fill(
                    child: CustomMultiChildLayout(
                      delegate: _NodeLayout(model),
                      children: [
                        for (final i in order)
                          LayoutId(
                            key: ValueKey(i),
                            id: i,
                            child: _Node(
                              key: Key('node$i'),
                              index: i,
                              model: model,
                              name: facts[i].name,
                              fact: state.factText(i),
                              color: colorForEntityType(facts[i].type),
                              selected: i == selected,
                              visible: model.go[i],
                              still: still,
                              onShow: onShow,
                              colors: colors,
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }
}

class _NodeLayout extends MultiChildLayoutDelegate {
  _NodeLayout(this.model) : super(relayout: model);

  final _MapModel model;

  @override
  void performLayout(Size size) {
    final sizes = [
      for (var i = 0; i < model.count; i++)
        layoutChild(
          i,
          BoxConstraints.loose(Size(math.max(0, size.width - 16), size.height)),
        ),
    ];
    model.layout(size, sizes);
    for (var i = 0; i < model.count; i++) {
      positionChild(
        i,
        Offset(model.drawX(i) - sizes[i].width / 2,
            model.drawY(i) - sizes[i].height / 2),
      );
    }
  }

  @override
  bool shouldRelayout(_NodeLayout old) => old.model != model;
}

class _Wires extends CustomPainter {
  _Wires(this.model, this.core) : super(repaint: model);

  final _MapModel model;
  final Offset core;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = const Color(0xFFC9BEB0)
      ..strokeWidth = 1.3;
    for (var i = 0; i < model.count; i++) {
      canvas.drawLine(core, Offset(model.drawX(i), model.drawY(i)), paint);
    }
  }

  @override
  bool shouldRepaint(_Wires old) => old.model != model || old.core != core;
}

/// One thing Lumen picked out: tap it, or pull it around.
class _Node extends StatelessWidget {
  const _Node({
    super.key,
    required this.index,
    required this.model,
    required this.name,
    required this.fact,
    required this.color,
    required this.selected,
    required this.visible,
    required this.still,
    required this.onShow,
    required this.colors,
  });

  final int index;
  final _MapModel model;
  final String name;
  final String fact;
  final Color color;
  final bool selected;
  final bool visible;
  final bool still;
  final ValueChanged<int> onShow;
  final LumenColors colors;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: selected,
      label: '$name. $fact',
      excludeSemantics: true,
      onTap: () => onShow(index),
      child: AnimatedOpacity(
        opacity: visible ? 1 : 0,
        duration: still ? Duration.zero : const Duration(milliseconds: 500),
        child: IgnorePointer(
          ignoring: !visible,
          // Wins at once, so neither the page nor the edge swipe takes the
          // drag.
          child: RawGestureDetector(
            behavior: HitTestBehavior.opaque,
            gestures: {
              EagerGestureRecognizer:
                  GestureRecognizerFactoryWithHandlers<EagerGestureRecognizer>(
                EagerGestureRecognizer.new,
                (_) {},
              ),
            },
            child: Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: (e) {
                if (model.finger[index] != null) return;
                model.finger[index] = e.pointer;
                model.drag[index] = true;
                onShow(index);
              },
              onPointerMove: (e) {
                if (e.pointer != model.finger[index]) return;
                model.dragBy(index, e.delta, e.timeStamp.inMicroseconds / 1000);
              },
              onPointerUp: (e) {
                if (e.pointer != model.finger[index]) return;
                model.finger[index] = null;
                model.release(index, e.timeStamp.inMicroseconds / 1000);
              },
              onPointerCancel: (e) {
                if (e.pointer != model.finger[index]) return;
                model.finger[index] = null;
                model.release(index, e.timeStamp.inMicroseconds / 1000);
              },
              child: AnimatedContainer(
                duration:
                    still ? Duration.zero : const Duration(milliseconds: 200),
                constraints: const BoxConstraints(minHeight: 44),
                padding: const EdgeInsets.only(left: 12, right: 15),
                decoration: BoxDecoration(
                  color: colors.card,
                  borderRadius: BorderRadius.circular(22),
                  border:
                      Border.all(color: selected ? colors.ink : colors.border),
                  boxShadow: [
                    if (selected)
                      const BoxShadow(
                        color: Color(0xFFE6DFD3),
                        offset: Offset(0, 7),
                        spreadRadius: -1,
                      ),
                  ],
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 11,
                      height: 11,
                      decoration: BoxDecoration(
                        color: color,
                        shape: BoxShape.circle,
                        boxShadow: [
                          BoxShadow(
                              color: color.withValues(alpha: .55),
                              blurRadius: 11),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        name,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.fade,
                        style: introText(context,
                            size: 14,
                            weight: FontWeight.w500,
                            color: colors.ink),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
