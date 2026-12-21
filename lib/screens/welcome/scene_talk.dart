import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../logic/intro_stories.dart';
import '../../theme/lumen_colors.dart';
import '../../theme/lumen_text.dart';
import 'light.dart';
import 'scene_parts.dart';

/// Scene one: pick a thought, then hold the light and "say" it. Nothing is
/// recorded; the words are written and come one by one.
class TalkScene extends StatefulWidget {
  const TalkScene({super.key, required this.state, required this.onNext});

  final IntroState state;
  final VoidCallback onNext;

  @override
  State<TalkScene> createState() => _TalkSceneState();
}

class _TalkSceneState extends State<TalkScene> {
  static const _wordGap = Duration(milliseconds: 175);

  /// Shorter than this and a press is a tap, which plays on by itself.
  static const _tapTime = Duration(milliseconds: 260);

  late final AppLifecycleListener _lifecycle;
  Timer? _words;
  Timer? _tapWindow;
  Timer? _replyAfter;
  Timer? _readyAfter;

  bool _heldLong = false;

  /// Speaking has begun at least once: the choices are gone.
  bool _going = false;
  bool _paused = false;
  bool _done = false;
  bool _replied = false;
  bool _ready = false;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onInactive: _pause);
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _words?.cancel();
    _tapWindow?.cancel();
    _replyAfter?.cancel();
    _readyAfter?.cancel();
    super.dispose();
  }

  bool get _speaking => _words != null;

  void _start() {
    if (_done || _speaking) return;
    setState(() {
      _going = true;
      _words = Timer.periodic(_wordGap, (_) => _tick());
    });
  }

  void _tick() {
    if (!widget.state.finished) {
      widget.state.sayNext();
    } else {
      _finish();
    }
  }

  void _halt() {
    _words?.cancel();
    _words = null;
  }

  void _finish() {
    setState(() {
      _halt();
      _done = true;
    });
    _replyAfter = Timer(const Duration(milliseconds: 550), () {
      setState(() => _replied = true);
    });
    _readyAfter = Timer(const Duration(milliseconds: 1300), () {
      setState(() => _ready = true);
    });
  }

  void _pause() {
    if (!_speaking) return;
    // Every word is said: there is nothing to carry on with.
    if (widget.state.finished) return _finish();
    setState(() {
      _halt();
      _paused = true;
    });
  }

  /// The fingers on the light. The first down starts, the last up ends;
  /// a second finger changes nothing.
  final _fingers = <int>{};

  void _down(PointerDownEvent e) {
    if (!_fingers.add(e.pointer) || _fingers.length > 1) return;
    _heldLong = false;
    _tapWindow?.cancel();
    _tapWindow = Timer(_tapTime, () => _heldLong = true);
    if (!_done && !_speaking) unawaited(HapticFeedback.lightImpact());
    _start();
  }

  void _up(PointerUpEvent e) {
    if (!_fingers.remove(e.pointer) || _fingers.isNotEmpty) return;
    _tapWindow?.cancel();
    // A tap keeps talking.
    if (_heldLong) _pause();
  }

  void _cancelled(PointerCancelEvent e) {
    _fingers.remove(e.pointer);
    if (_fingers.isEmpty) _tapWindow?.cancel();
    _pause();
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    final short = isShortPhone(context);
    final still = MediaQuery.disableAnimationsOf(context);
    Duration ms(int n) => still ? Duration.zero : Duration(milliseconds: n);
    // The prototype breaks the headline in two; with larger text it wraps.
    final plainText = MediaQuery.textScalerOf(context).scale(10) <= 10;
    final tip = _done
        ? ''
        : _speaking
            ? 'Listening'
            : _paused
                ? 'Hold to carry on'
                : 'Hold to talk';

    return ListenableBuilder(
      listenable: widget.state,
      builder: (context, _) {
        final story = widget.state.story;
        return ScenePage(
          top: [
            Rise(
              child: Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Text(
                  plainText
                      ? 'No blank page.\nJust say it.'
                      : 'No blank page. Just say it.',
                  style: introTitle(context),
                ),
              ),
            ),
            Rise(
              order: 1,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 330),
                child: Text(
                  _going
                      ? 'Take your time. It waits.'
                      : 'Pick a thought, then hold the light and let it out.',
                  style: introText(context, size: short ? 14 : 15),
                ),
              ),
            ),
            Rise(order: 2, child: _chips(context, ms)),
            Padding(
              padding: const EdgeInsets.only(top: 22),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _Who(
                    label: 'You',
                    dot: colors.amber,
                    color: colors.youLabel,
                    visible: _going,
                    fade: ms(400),
                  ),
                  SpokenWords(
                    text: story.said,
                    shown: widget.state.saidWords,
                    fade: ms(400),
                    style: introText(context,
                        size: 17, color: colors.ink, height: 1.5),
                  ),
                  if (_replied) _Reply(story.reply, still: still),
                ],
              ),
            ),
          ],
          bottom: [
            Rise(order: 3, child: _dock(context, tip)),
            IgnorePointer(
              ignoring: !_ready,
              child: ExcludeSemantics(
                excluding: !_ready,
                child: AnimatedOpacity(
                  opacity: _ready ? 1 : 0,
                  duration: ms(400),
                  child: AnimatedSlide(
                    offset: Offset(0, _ready ? 0 : 8 / 58),
                    duration: ms(200),
                    curve: introEase,
                    child: IntroButton(
                      key: const Key('welcomeNext'),
                      label: 'See what it kept',
                      onPressed: widget.onNext,
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  /// The three thoughts to pick from; they fold away once speaking starts.
  Widget _chips(BuildContext context, Duration Function(int) ms) {
    final colors = context.lumenColors;
    return ExcludeSemantics(
      excluding: _going,
      child: IgnorePointer(
        ignoring: _going,
        child: ClipRect(
          child: AnimatedAlign(
            alignment: Alignment.topCenter,
            heightFactor: _going ? 0 : 1,
            duration: ms(600),
            curve: introEase,
            child: AnimatedOpacity(
              opacity: _going ? 0 : 1,
              duration: ms(400),
              child: Padding(
                key: const Key('talkChips'),
                padding: const EdgeInsets.only(top: 20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final (i, story) in introStories.indexed) ...[
                      if (i > 0) const SizedBox(height: 8),
                      _Chip(
                        label: story.chip,
                        picked: identical(story, widget.state.story),
                        onTap: () => widget.state.pick(i),
                        colors: colors,
                        fade: ms(250),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// The light to hold, and what it says it is doing.
  Widget _dock(BuildContext context, String tip) {
    final short = isShortPhone(context);
    return ConstrainedBox(
      constraints: BoxConstraints(minHeight: short ? 104 : 118),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        mainAxisSize: MainAxisSize.min,
        children: [
          Semantics(
            key: const Key('talkLight'),
            button: true,
            label: 'Hold to speak',
            excludeSemantics: true,
            // A screen reader's tap cannot hold, so it plays to the end.
            onTap: _start,
            child: Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: _down,
              onPointerUp: _up,
              onPointerCancel: _cancelled,
              child: SizedBox.square(
                dimension: 76,
                child: Center(
                  child: LightAnchor(
                    scene: 1,
                    size: 68,
                    look: LightLook.mic,
                    pulsing: !_going,
                    speaking: _speaking,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 12),
          Semantics(
            liveRegion: true,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 20),
              child: Text(tip, style: introText(context, size: 13)),
            ),
          ),
        ],
      ),
    );
  }
}

/// One thought to pick: a ring that fills, and the words.
class _Chip extends StatelessWidget {
  const _Chip({
    required this.label,
    required this.picked,
    required this.onTap,
    required this.colors,
    required this.fade,
  });

  final String label;
  final bool picked;
  final VoidCallback onTap;
  final LumenColors colors;
  final Duration fade;

  @override
  Widget build(BuildContext context) => Pressable(
        onPressed: onTap,
        selected: picked,
        child: AnimatedContainer(
          duration: fade,
          constraints: const BoxConstraints(minHeight: 50),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          decoration: BoxDecoration(
            color: colors.card,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: picked ? colors.ink : colors.border),
          ),
          child: Row(
            children: [
              AnimatedContainer(
                duration: fade,
                width: 18,
                height: 18,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: picked ? colors.ink : colors.border,
                    width: picked ? 5.5 : 1.5,
                  ),
                ),
              ),
              const SizedBox(width: 11),
              Expanded(
                child:
                    Text(label, style: introText(context, color: colors.ink)),
              ),
            ],
          ),
        ),
      );
}

/// "You" or "Lumen" with its colour dot, above what was said.
class _Who extends StatelessWidget {
  const _Who({
    required this.label,
    required this.dot,
    required this.color,
    required this.visible,
    required this.fade,
  });

  final String label;
  final Color dot;
  final Color color;
  final bool visible;
  final Duration fade;

  @override
  Widget build(BuildContext context) => AnimatedOpacity(
        opacity: visible ? 1 : 0,
        duration: fade,
        child: Padding(
          padding: const EdgeInsets.only(bottom: 9),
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

/// Lumen's answer, easing up into place.
class _Reply extends StatelessWidget {
  const _Reply(this.text, {required this.still});

  final String text;
  final bool still;

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: still ? Duration.zero : const Duration(milliseconds: 700),
      curve: introEase,
      builder: (_, v, child) => Opacity(
        opacity: v,
        child:
            Transform.translate(offset: Offset(0, 8 * (1 - v)), child: child),
      ),
      child: Padding(
        padding: const EdgeInsets.only(top: 22),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _Who(
              label: 'Lumen',
              dot: colors.sage,
              color: colors.lumenLabel,
              visible: true,
              fade: Duration.zero,
            ),
            Semantics(
              liveRegion: true,
              child: Text(
                text,
                style: LumenText.display(
                  size: 21,
                  height: 1.3,
                  color: colors.lumenBody,
                ).copyWith(leadingDistribution: TextLeadingDistribution.even),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
