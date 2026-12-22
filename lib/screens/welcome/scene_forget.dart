import 'dart:async';
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';

import '../../logic/intro_stories.dart';
import '../../models/entity.dart';
import '../../services/key_setup_service.dart' show OldRows;
import '../../theme/lumen_colors.dart';
import '../privacy/who_hears_you_screen.dart';
import 'light.dart';
import 'scene_parts.dart';

/// Scene four: take memories off the list, flip Off the record, and read who
/// hears you. Nothing here is saved; it only shows what the real controls do.
class ForgetScene extends StatefulWidget {
  const ForgetScene({super.key, required this.state, required this.onNext});

  final IntroState state;
  final VoidCallback onNext;

  @override
  State<ForgetScene> createState() => _ForgetSceneState();
}

class _ForgetSceneState extends State<ForgetScene> {
  /// The row being asked about; only one at a time.
  int? _asking;

  /// What was last taken off the list, for the line under it.
  ({String name, bool person})? _told;
  bool _off = false;

  @override
  void dispose() {
    // Coming back to this scene, or to the map, shows everything again.
    widget.state.restore();
    super.dispose();
  }

  /// The cross goes as the question comes, so VoiceOver is told what changed.
  void _ask(int i) {
    setState(() => _asking = i);
    final fact = widget.state.story.facts[i];
    _announce('${fact.name}. ${_consequence(fact.type == EntityType.person)}');
  }

  void _toggleOff() {
    setState(() => _off = !_off);
    // The hint is only spoken when the switch is reached, not as it changes.
    _announce(_offLine(_off));
  }

  void _announce(String message) => unawaited(SemanticsService.sendAnnouncement(
      View.of(context), message, Directionality.of(context)));

  void _forget(int i) {
    unawaited(HapticFeedback.lightImpact());
    final fact = widget.state.story.facts[i];
    setState(() {
      widget.state.remove(i);
      _asking = null;
      _told = (name: fact.name, person: fact.type == EntityType.person);
    });
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    final short = isShortPhone(context);
    final facts = widget.state.story.facts;
    final removed = widget.state.removed;
    final told = _told;
    final plainText = MediaQuery.textScalerOf(context).scale(10) <= 10;
    return ScenePage(
      top: [
        Rise(
          child: Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Text(
              // A short phone fits it on one line, as in the prototype.
              plainText && !short
                  ? 'It lets go\nwhen you ask.'
                  : 'It lets go when you ask.',
              style: introTitle(context),
            ),
          ),
        ),
        Rise(
          order: 1,
          child: Text('You decide what stays. Try removing something.',
              style: introText(context, size: short ? 14 : 15)),
        ),
        Rise(
          order: 2,
          child: AnimatedContainer(
            key: const Key('keepList'),
            duration: MediaQuery.disableAnimationsOf(context)
                ? Duration.zero
                : const Duration(milliseconds: 500),
            curve: introEase,
            margin: EdgeInsets.only(top: short ? 13 : 20),
            // With every row gone, the padding would be left as a grey bar.
            padding: removed.length == facts.length
                ? EdgeInsets.zero
                : const EdgeInsets.fromLTRB(16, 5, 5, 5),
            decoration: BoxDecoration(
              color: colors.muted,
              borderRadius: BorderRadius.circular(18),
            ),
            child: Column(
              children: [
                for (final (i, fact) in facts.indexed)
                  _KeepRow(
                    key: Key('keepRow$i'),
                    name: fact.name,
                    fact: widget.state.factText(i),
                    color: LumenColors.entityColors[fact.type]!,
                    person: fact.type == EntityType.person,
                    gone: removed.contains(i),
                    asking: _asking == i,
                    onAsk: () => _ask(i),
                    onKeep: () => setState(() => _asking = null),
                    onForget: () => _forget(i),
                  ),
              ],
            ),
          ),
        ),
        Padding(
          padding: EdgeInsets.fromLTRB(2, short ? 8 : 12, 2, short ? 6 : 10),
          child: told == null
              ? const SizedBox.shrink()
              : Semantics(
                  liveRegion: true,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 44),
                    child: Text.rich(
                      TextSpan(
                        children: [
                          TextSpan(
                            text: told.person
                                ? '${told.name} is forgotten.'
                                : '${told.name} is removed.',
                            style: TextStyle(
                                color: colors.ink, fontWeight: FontWeight.w500),
                          ),
                          TextSpan(
                              text: told.person
                                  ? " Lumen won't bring them up again."
                                  : ' Lumen will stop using this.'),
                        ],
                      ),
                      style: introText(context, size: 14),
                    ),
                  ),
                ),
        ),
        Rise(
          order: 3,
          child: _OffTheRecord(
            on: _off,
            onToggle: _toggleOff,
          ),
        ),
        Rise(
          order: 4,
          child: Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Align(
              alignment: Alignment.centerLeft,
              child: _WhoHearsLink(
                onPressed: () => unawaited(showWhoHearsYou(
                  context,
                  sealedAccount: true,
                  oldRows: OldRows.none,
                )),
              ),
            ),
          ),
        ),
      ],
      bottom: [
        Padding(
          padding: EdgeInsets.only(top: short ? 12 : 16),
          child: Rise(
            order: 5,
            child: IntroButton(
              key: const Key('welcomeNext'),
              label: 'Make it mine',
              onPressed: widget.onNext,
            ),
          ),
        ),
      ],
    );
  }
}

/// What removing a memory does.
String _consequence(bool person) =>
    person ? "Lumen won't bring them up again." : 'Lumen will stop using this.';

/// One memory: its colour, name and fact, then the cross; asked, Keep and
/// Forget (Remove for things). A removed row folds away and blurs out.
class _KeepRow extends StatelessWidget {
  const _KeepRow({
    super.key,
    required this.name,
    required this.fact,
    required this.color,
    required this.person,
    required this.gone,
    required this.asking,
    required this.onAsk,
    required this.onKeep,
    required this.onForget,
  });

  final String name;
  final String fact;
  final Color color;
  final bool person;
  final bool gone;
  final bool asking;
  final VoidCallback onAsk;
  final VoidCallback onKeep;
  final VoidCallback onForget;

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    final short = isShortPhone(context);
    final still = MediaQuery.disableAnimationsOf(context);
    final big = MediaQuery.textScalerOf(context).scale(10) > 13;
    final line = asking ? _consequence(person) : fact;

    final text = Semantics(
      label: '$name. $line',
      excludeSemantics: true,
      child: Padding(
        padding: EdgeInsets.symmetric(vertical: short ? 5 : 9),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(name,
                style: introText(context,
                    size: 14, height: 1.35, color: colors.ink)),
            // What changed because someone was forgotten arrives with a rise.
            asking
                ? Text(line,
                    style: introText(context,
                        size: 13, height: 1.35, color: colors.ink))
                : SwapIn(
                    id: fact,
                    child: Text(line,
                        style: introText(context, size: 13, height: 1.35)),
                  ),
          ],
        ),
      ),
    );

    final cross = asking
        ? const SizedBox.shrink()
        : Semantics(
            button: true,
            label: 'Remove $name',
            excludeSemantics: true,
            onTap: onAsk,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onAsk,
              child: SizedBox.square(
                dimension: 44,
                child: Center(
                  child: CustomPaint(
                    size: const Size.square(13),
                    painter: _Cross(colors.mutedForeground),
                  ),
                ),
              ),
            ),
          );

    final choices = Padding(
      padding: const EdgeInsets.only(right: 7),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _Pill(label: 'Keep', onPressed: onKeep),
          const SizedBox(width: 4),
          _Pill(
              label: person ? 'Forget' : 'Remove',
              filled: true,
              onPressed: onForget),
        ],
      ),
    );

    final dot = Container(
      width: 9,
      height: 9,
      decoration: BoxDecoration(color: color, shape: BoxShape.circle),
    );

    // Large text has no room beside the words for both choices.
    final content = big
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  dot,
                  const SizedBox(width: 11),
                  Expanded(child: text),
                  cross,
                ],
              ),
              if (asking)
                Padding(
                    padding: const EdgeInsets.only(left: 20), child: choices),
            ],
          )
        : Row(
            children: [
              dot,
              const SizedBox(width: 11),
              Expanded(child: text),
              if (asking) choices else cross,
            ],
          );

    Duration ms(int n) => still ? Duration.zero : Duration(milliseconds: n);
    return TweenAnimationBuilder<double>(
      tween: Tween(end: gone ? 0 : 1),
      duration: ms(500),
      curve: introEase,
      builder: (_, open, child) => ExcludeSemantics(
        excluding: gone,
        child: IgnorePointer(
          ignoring: gone,
          child: ClipRect(
            child: Align(
              alignment: Alignment.topCenter,
              heightFactor: open,
              child: child,
            ),
          ),
        ),
      ),
      child: TweenAnimationBuilder<double>(
        tween: Tween(end: gone ? 0 : 1),
        duration: ms(400),
        curve: Curves.ease,
        builder: (_, v, child) => Opacity(
          opacity: v,
          child: ImageFiltered(
            enabled: v < 1,
            imageFilter: _blur(7 * (1 - v)),
            child: child,
          ),
        ),
        child: content,
      ),
    );
  }

  static ImageFilter _blur(double sigma) => ImageFilter.blur(
        sigmaX: sigma,
        sigmaY: sigma,
        tileMode: TileMode.decal,
      );
}

/// Keep, or Forget: 36 pt tall to look at, 44 pt to touch.
class _Pill extends StatelessWidget {
  const _Pill(
      {required this.label, required this.onPressed, this.filled = false});

  final String label;
  final VoidCallback onPressed;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    return Semantics(
      button: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onPressed,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44, minWidth: 44),
          child: Center(
            widthFactor: 1,
            child: Container(
              height: 36,
              padding: const EdgeInsets.symmetric(horizontal: 13),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: filled ? colors.ink : null,
                borderRadius: BorderRadius.circular(18),
              ),
              child: Text(
                label,
                style: introText(context,
                    size: 13,
                    height: 1,
                    weight: FontWeight.w500,
                    color: filled ? colors.paper : colors.ink),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Cross extends CustomPainter {
  _Cross(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) => canvas.drawPath(
        Path()
          ..moveTo(1.5, 1.5)
          ..lineTo(11.5, 11.5)
          ..moveTo(11.5, 1.5)
          ..lineTo(1.5, 11.5),
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.8
          ..strokeCap = StrokeCap.round,
      );

  @override
  bool shouldRepaint(_Cross old) => color != old.color;
}

/// What Off the record is doing.
String _offLine(bool on) => on
    ? "Lumen won't save what you say while this is on. "
        'Your voice still goes to Google so Lumen can answer.'
    : 'Lumen is keeping what matters.';

/// The switch. Its thumb is the light, which turns hollow when it is on.
class _OffTheRecord extends StatelessWidget {
  const _OffTheRecord({required this.on, required this.onToggle});

  final bool on;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    final short = isShortPhone(context);
    final still = MediaQuery.disableAnimationsOf(context);
    final line = _offLine(on);
    return Semantics(
      enabled: true,
      toggled: on,
      label: 'Off the record',
      // Not the value: iOS drops a switch's value and speaks its hint.
      hint: line,
      excludeSemantics: true,
      onTap: onToggle,
      child: GestureDetector(
        key: const Key('offTheRecord'),
        behavior: HitTestBehavior.opaque,
        onTap: onToggle,
        child: Container(
          width: double.infinity,
          padding: EdgeInsets.fromLTRB(2, short ? 10 : 15, 2, 0),
          decoration: BoxDecoration(
            border: Border(top: BorderSide(color: colors.border)),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Off the record',
                        style: introText(context,
                            size: 15,
                            height: 1.4,
                            weight: FontWeight.w500,
                            color: colors.ink)),
                    Text(line,
                        style: introText(context, size: 13, height: 1.4)),
                  ],
                ),
              ),
              const SizedBox(width: 14),
              AnimatedContainer(
                duration:
                    still ? Duration.zero : const Duration(milliseconds: 400),
                width: 58,
                height: 34,
                padding: const EdgeInsets.all(4),
                decoration: BoxDecoration(
                  color: on ? colors.ink : colors.secondary,
                  border: Border.all(color: on ? colors.ink : colors.border),
                  borderRadius: BorderRadius.circular(17),
                ),
                // The light follows its anchor, so the glide is the anchor's.
                child: AnimatedAlign(
                  duration:
                      still ? Duration.zero : const Duration(milliseconds: 850),
                  curve: introEase,
                  alignment: on ? Alignment.centerRight : Alignment.centerLeft,
                  child: LightAnchor(
                    scene: 4,
                    size: 24,
                    look: on ? LightLook.hollow : LightLook.plain,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// "Who hears you?", underlined in the border colour.
class _WhoHearsLink extends StatelessWidget {
  const _WhoHearsLink({required this.onPressed});

  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    return Semantics(
      button: true,
      child: GestureDetector(
        key: const Key('whoHearsYou'),
        behavior: HitTestBehavior.opaque,
        onTap: onPressed,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44, minWidth: 44),
          child: Align(
            alignment: Alignment.centerLeft,
            widthFactor: 1,
            child: Container(
              padding: const EdgeInsets.only(bottom: 3),
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: colors.border)),
              ),
              child: Text('Who hears you?',
                  style: introText(context,
                      size: 14, height: 1.2, color: colors.ink)),
            ),
          ),
        ),
      ),
    );
  }
}
