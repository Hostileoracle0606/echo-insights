import 'package:flutter/material.dart' hide Step;

import '../../../theme/lumen_colors.dart';
import '../../../widgets/beta_badge.dart';
import '../../../widgets/lumen_ui.dart';
import 'film_controller.dart';
import 'film_parts.dart';

// The introduction's panes between the opening and the first conversation.

const _brooklyn = Color(0xFF5B8A72);
const _packing = Color(0xFF4AA39E);
const _mostly = Color(0xFFB85A8A);
const mayaColor = Color(0xFFC97B3A);

TextStyle _youStyle(BuildContext context) =>
    lumenText(context, size: 18, height: 1.45, color: context.lumenColors.ink);

TextStyle _lumenStyle(BuildContext context, {double size = 25}) =>
    lumenSerif(context,
        size: size, height: 1.2, color: context.lumenColors.lumenBody);

TextStyle _strong(BuildContext context, {double size = 16}) =>
    lumenText(context,
        size: size,
        height: 1.35,
        weight: FontWeight.w500,
        color: context.lumenColors.ink);

/// One pane of the film: on screen from its time until the next one's.
class PaneFrame extends StatelessWidget {
  const PaneFrame({
    super.key,
    required this.pane,
    required this.child,
    this.climbs = false,
  });

  final Pane pane;
  final bool climbs;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final film = FilmScope.of(context);
    final t = film.time;
    // Kept a little before and after, so the light can find its places.
    if (t < pane.from - 1 || t > pane.end + 2) return const SizedBox.shrink();
    final first = pane == Pane.open;
    final q = pane == Pane.begin
        ? 0.0
        : clamp01((t - (first ? 6.32 : pane.end - .5)) / (first ? .9 : .5));
    final on = t >= pane.from - .001 && q < 1;
    final y = film.calm
        ? 0.0
        : (climbs ? 80 * (1 - easeOut((t - pane.from) / 1.1)) : 0) -
            (climbs ? 90 : 26) * q * q;
    return IgnorePointer(
      ignoring: !on || q > .3,
      child: Opacity(
        opacity: !on ? 0 : (film.calm ? 1 : 1 - q),
        child: Transform.translate(offset: Offset(0, y), child: child),
      ),
    );
  }
}

/// Where a pane's words start, and how tall the page is.
class StageSize extends InheritedWidget {
  const StageSize({
    super.key,
    required this.height,
    required this.header,
    required super.child,
  });

  final double height;

  /// Top of the row with Back and Skip.
  final double header;
  double get top => header + 60;

  static StageSize of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<StageSize>()!;

  @override
  bool updateShouldNotify(StageSize old) =>
      old.height != height || old.header != header;
}

class _Climbing extends StatelessWidget {
  const _Climbing({
    required this.pane,
    required this.title,
    required this.steps,
    this.end = 218,
  });

  final Pane pane;
  final Widget title;
  final List<Step> steps;

  /// How far above the bottom of the page the newest line rests.
  final double end;

  @override
  Widget build(BuildContext context) {
    final stage = StageSize.of(context);
    return PaneFrame(
      pane: pane,
      climbs: true,
      child: Padding(
        padding: EdgeInsets.fromLTRB(24, stage.top, 24, 0),
        child: ClimbingLines(
          title: title,
          steps: steps,
          end: stage.height - stage.top - end,
        ),
      ),
    );
  }
}

Step _says(
  BuildContext context, {
  required bool lumen,
  required double at,
  required Widget words,
  double above = 28,
  String? label,
}) =>
    Step(
      at,
      Padding(
        padding: EdgeInsets.only(top: above),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Cue.fade(at - .2,
                child: lumen
                    ? const SpeakerLabel.lumen(bottom: 8)
                    : SpeakerLabel.you(text: label ?? 'You', bottom: 8)),
            words,
          ],
        ),
      ),
    );

Step _caption(BuildContext context, double at, Widget child) =>
    Step(0, Caption(child: Cue.up(at, child: child)));

class StartPane extends StatelessWidget {
  const StartPane({super.key});

  @override
  Widget build(BuildContext context) {
    final from = Pane.start.from;
    return _Climbing(
      pane: Pane.start,
      title: PaneTitle('So, do I just\nstart talking?', at: from + .05),
      steps: [
        _caption(
          context,
          from + .55,
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text.rich(
              TextSpan(children: [
                TextSpan(
                    text: 'Yes, whenever you feel ready.\n',
                    style: _strong(context, size: 18).copyWith(height: 1.5)),
                const TextSpan(
                    text: "Lumen will say hello first, and there's\n"
                        'no wrong way to answer.'),
              ]),
              style: lumenText(context, size: 18),
            ),
          ),
        ),
        _caption(
          context,
          from + 1.3,
          Padding(
            padding: const EdgeInsets.only(top: 44),
            child: Text(
              "It's natural to wonder about a few things.\n"
              'We can go through them together.',
              style: lumenText(context, size: 18),
            ),
          ),
        ),
      ],
    );
  }
}

Widget _answer(BuildContext context, String text) => Padding(
      padding: const EdgeInsets.only(top: 2, bottom: 6),
      child: Text(text, style: lumenText(context)),
    );

class WordsPane extends StatelessWidget {
  const WordsPane({super.key});

  @override
  Widget build(BuildContext context) => _Climbing(
        pane: Pane.words,
        title: const PaneTitle("I don't know\nwhat to say?",
            at: 9.95, whatIf: true),
        steps: [
          _caption(
              context,
              10.6,
              _answer(
                  context,
                  "That's perfectly all right. You're welcome to\n"
                  'say just that, and Lumen will gently help you\n'
                  'find a way in.')),
          _says(context,
              lumen: false,
              at: 10.7,
              above: 30,
              words: SaidWords.even("I don't really know what to say.",
                  at: 10.7, gap: .14, style: _youStyle(context))),
          _says(context,
              lumen: true,
              at: 13.8,
              words: SaidWords.even(
                  "That's all right. Is there someone who's been on your mind?",
                  at: 13.8,
                  gap: .13,
                  style: _lumenStyle(context))),
          _says(context,
              lumen: false,
              at: 16.6,
              words: SaidWords.even('Maya, I suppose.',
                  at: 16.6, gap: .25, style: _youStyle(context))),
        ],
      );
}

const _said =
    "It's Maya, she's moving. Well, not yet. Next month, to Brooklyn. "
    "I said I'd help her pack, and I'm happy for her.";

class JumblePane extends StatelessWidget {
  const JumblePane({super.key});

  @override
  Widget build(BuildContext context) => _Climbing(
        pane: Pane.jumble,
        title: const PaneTitle('it comes out\nin a jumble?',
            at: 18.99, whatIf: true),
        steps: [
          _caption(
              context,
              19.64,
              _answer(
                  context,
                  "Most thoughts do. There's no need to tidy\n"
                  'them first. Lumen will listen for what matters\n'
                  'to you, and ask about it.')),
          _says(context,
              lumen: false,
              at: 19.7,
              above: 30,
              words: SaidWords([
                for (final (i, w) in _said.split(' ').indexed)
                  SaidWord(w, 19.7 + i * .065),
                const SaidWord('Mostly.', 21.6, markAt: 22.65),
              ], style: _youStyle(context))),
          _says(context,
              lumen: true,
              at: 23.45,
              words: SaidWords.even("Mostly. What's the other part?",
                  at: 23.45, gap: .11, style: _lumenStyle(context))),
        ],
      );
}

class MinutePane extends StatelessWidget {
  const MinutePane({super.key});

  @override
  Widget build(BuildContext context) {
    final rule = Expanded(
        child: Container(height: 1, color: context.lumenColors.border));
    return _Climbing(
      pane: Pane.minute,
      title: const PaneTitle('I need\na minute?', at: 24.76, whatIf: true),
      steps: [
        _caption(
            context,
            25.41,
            _answer(
                context,
                'Please take one. You can pause, and come\n'
                "back when you're ready. If Lumen speaks too\n"
                "soon, it's fine to talk over it.")),
        _says(context,
            lumen: true,
            at: 25.25,
            above: 30,
            words: SaidWords.even("Mostly. What's the other part?",
                at: 25.25, gap: .04, style: _lumenStyle(context))),
        Step(
          27.65,
          Cue.fade(
            27.65,
            child: Padding(
              padding: const EdgeInsets.only(top: 30, bottom: 2),
              child: Row(children: [
                rule,
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Text('You paused for a while',
                      style: lumenText(context, size: 14, height: 20 / 14)),
                ),
                rule,
              ]),
            ),
          ),
        ),
        _says(context,
            lumen: false,
            at: 30.1,
            words: SaidWords.even("I'm going to miss her.",
                at: 30.1, gap: .15, style: _youStyle(context))),
      ],
    );
  }
}

class CompanyPane extends StatelessWidget {
  const CompanyPane({super.key});

  @override
  Widget build(BuildContext context) => _Climbing(
        pane: Pane.company,
        title: const PaneTitle("I'm not\nalone?", at: 31.55, whatIf: true),
        steps: [
          _caption(
              context,
              32.2,
              _answer(
                  context,
                  "You're welcome to type instead, and to mute\n"
                  'Lumen. Its replies will be on the screen for\n'
                  'you to read quietly.')),
          _says(context,
              lumen: false,
              label: 'You, typing',
              at: 36.45,
              above: 30,
              words: SaidWords.even("I haven't told her that yet.",
                  at: 36.45, gap: 0, style: _youStyle(context))),
          _says(context,
              lumen: true,
              at: 36.7,
              words: SaidWords.even('Would you like to, when it feels right?',
                  at: 36.7, gap: .09, style: _lumenStyle(context))),
        ],
      );
}

class FinishPane extends StatelessWidget {
  const FinishPane({super.key, required this.spots});
  final Spots spots;

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    return _Climbing(
      pane: Pane.finish,
      end: 154,
      title: const PaneTitle('And how do\nI finish?', at: 38.29),
      steps: [
        _caption(
          context,
          38.79,
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text.rich(
              TextSpan(children: [
                TextSpan(
                    text: 'You may stop whenever it feels right.\n',
                    style: _strong(context, size: 18).copyWith(height: 1.5)),
                const TextSpan(
                    text: 'A few minutes is plenty, and so is\n'
                        'a single thought.'),
              ]),
              style: lumenText(context, size: 18),
            ),
          ),
        ),
        Step(
          40.65,
          Cue.up(
            40.65,
            child: Padding(
              // Room for the card's shadow.
              padding: const EdgeInsets.only(top: 52, bottom: 7),
              child: LumenCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Today',
                        style: lumenText(context,
                            size: 13,
                            height: 20 / 13,
                            weight: FontWeight.w500)),
                    const SizedBox(height: 6),
                    Text.rich(
                      TextSpan(children: [
                        const TextSpan(text: "Maya's move"),
                        WidgetSpan(
                          alignment: PlaceholderAlignment.aboveBaseline,
                          baseline: TextBaseline.alphabetic,
                          child: Padding(
                            padding: const EdgeInsets.only(left: 3),
                            child: LightPlace(Spot.card, spots,
                                child: const LightDot()),
                          ),
                        ),
                      ]),
                      style: lumenTitle(context)
                          .copyWith(fontSize: 34, height: 1.1),
                    ),
                    const SizedBox(height: 20),
                    Cue.fade(41,
                        child: Text('What you talked about',
                            style: lumenText(context,
                                size: 13,
                                height: 20 / 13,
                                weight: FontWeight.w600,
                                color: colors.lumenLabel))),
                    const SizedBox(height: 6),
                    SaidWords.even(
                      'Maya is moving to Brooklyn next month. '
                      "You're happy for her, and you're going to miss her.",
                      at: 41.2,
                      gap: .095,
                      style: lumenText(context, size: 17, color: colors.ink),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        Step(
          42.3,
          Caption(
            child: Cue.up(
              42.5,
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.only(top: 19),
                child: Text(
                  'When you finish, Lumen writes a short card\n'
                  'like this for you to keep.',
                  textAlign: TextAlign.center,
                  style: lumenText(context, size: 15),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// A pane whose title stays put at the top.
class _Still extends StatelessWidget {
  const _Still(
      {required this.pane, required this.title, required this.children});

  final Pane pane;
  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => PaneFrame(
        pane: pane,
        child: Padding(
          padding: EdgeInsets.fromLTRB(24, StageSize.of(context).top, 24, 46),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              PaneTitle(title, at: pane.from + .2),
              ...children,
            ],
          ),
        ),
      );
}

typedef _Fact = ({
  String name,
  Color color,
  String fact,
  Offset at,
  double cue
});

const List<_Fact> _facts = [
  (
    name: 'Maya',
    color: mayaColor,
    fact: 'Moving to Brooklyn next month. You said you would help her pack.',
    at: Offset(201, 146),
    cue: 44.65,
  ),
  (
    name: 'Brooklyn',
    color: _brooklyn,
    fact: 'Where Maya is going.',
    at: Offset(92, 50),
    cue: 45.4,
  ),
  (
    name: 'Packing',
    color: _packing,
    fact: 'Something you offered to do.',
    at: Offset(308, 40),
    cue: 46.75,
  ),
  (
    name: 'Mostly happy',
    color: _mostly,
    fact: 'How you feel about Maya leaving.',
    at: Offset(222, 254),
    cue: 48,
  ),
];

class RememberPane extends StatefulWidget {
  const RememberPane({super.key, required this.spots});
  final Spots spots;

  @override
  State<RememberPane> createState() => _RememberPaneState();
}

class _RememberPaneState extends State<RememberPane> {
  int _picked = 0;

  void _pick(int i) {
    FilmScope.of(context).hold();
    setState(() => _picked = i);
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    final film = FilmScope.of(context);
    final fact = _facts[_picked];
    return _Still(
      pane: Pane.remember,
      title: 'It remembers who\nand what matters.',
      children: [
        const SizedBox(height: 18),
        const Cue.fade(44.57, child: SpeakerLabel.you(bottom: 10)),
        SaidWords(
          const [
            SaidWord("It's", 44.2),
            SaidWord('Maya,', 44.36, underline: mayaColor),
            SaidWord("she's", 44.51),
            SaidWord('moving.', 44.66),
            SaidWord('Well,', 44.79),
            SaidWord('not', 44.86),
            SaidWord('yet.', 44.92),
            SaidWord('Next', 45.05),
            SaidWord('month,', 45.11),
            SaidWord('to', 45.18),
            SaidWord('Brooklyn.', 45.24, underline: _brooklyn),
            SaidWord('I', 45.42),
            SaidWord('said', 45.61),
            SaidWord("I'd", 45.79),
            SaidWord('help', 45.98),
            SaidWord('her', 46.16),
            SaidWord('pack,', 46.35, underline: _packing),
            SaidWord('and', 46.54),
            SaidWord("I'm", 46.72),
            SaidWord('happy', 46.9),
            SaidWord('for', 47.07),
            SaidWord('her.', 47.25),
            SaidWord('Mostly.', 47.64, underline: _mostly),
          ],
          from: .16,
          style: lumenText(context, size: 18, color: colors.ink),
        ),
        const Spacer(),
        SizedBox(
          height: 290,
          child: OverflowBox(
            maxWidth: stageWidth,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                Positioned.fill(
                    child: CustomPaint(painter: _LinesPainter(film.time))),
                for (final (i, f) in _facts.indexed)
                  Positioned(
                    left: f.at.dx,
                    top: f.at.dy,
                    child: FractionalTranslation(
                      translation: const Offset(-.5, -.5),
                      child: Cue.pop(f.cue, child: _node(i)),
                    ),
                  ),
              ],
            ),
          ),
        ),
        const Spacer(),
        Cue.up(
          52.45,
          child: LumenCard(
            radius: 20,
            minHeight: 100,
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
            child: Semantics(
              liveRegion: true,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(children: [
                    LightDot(size: 9, color: fact.color),
                    const SizedBox(width: 9),
                    Text(fact.name,
                        style: lumenSerif(context,
                            size: 22, height: 1.2, color: colors.ink)),
                  ]),
                  const SizedBox(height: 4),
                  Text(fact.fact,
                      style: lumenText(context, size: 15, height: 1.45)),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(height: 14),
      ],
    );
  }

  Widget _node(int i) {
    final colors = context.lumenColors;
    final f = _facts[i];
    final maya = i == 0;
    final picked = i == _picked;
    final dot = LightDot(size: maya ? 16 : 13, color: f.color);
    final node = Pressable(
      onPressed: () => _pick(i),
      child: Container(
        height: maya ? 68 : 50,
        padding: maya
            ? const EdgeInsets.only(left: 20, right: 26)
            : const EdgeInsets.only(left: 14, right: 18),
        decoration: BoxDecoration(
          color: colors.card,
          borderRadius: BorderRadius.circular(34),
          border: Border.all(
              color:
                  maya ? colors.amber : (picked ? colors.ink : colors.border)),
          boxShadow: [
            if (maya)
              BoxShadow(color: colors.amberSoft, spreadRadius: 8)
            else if (picked)
              ...lumenCardShadow,
          ],
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (maya) LightPlace(Spot.maya, widget.spots, child: dot) else dot,
            SizedBox(width: maya ? 11 : 9),
            Text(f.name,
                style: maya
                    ? lumenSerif(context,
                        size: 27, height: 1.2, color: colors.ink)
                    : _strong(context)),
          ],
        ),
      ),
    );
    return maya ? Pulse(at: const [52.05], radius: 34, child: node) : node;
  }
}

class _LinesPainter extends CustomPainter {
  _LinesPainter(this.t);
  final double t;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = const Color(0xFFC9BEB0)
      ..strokeWidth = 1.3;
    for (final (i, at) in const [49.55, 49.95, 50.35].indexed) {
      final p = easeOut((t - at) / .5);
      if (p <= 0) continue;
      final a = _facts[0].at, b = _facts[i + 1].at;
      canvas.drawLine(a, Offset.lerp(a, b, p)!, paint);
    }
  }

  @override
  bool shouldRepaint(_LinesPainter old) => old.t != t;
}

class ComeBackPane extends StatelessWidget {
  const ComeBackPane({super.key, required this.spots});
  final Spots spots;

  static const _days = ['Today', 'Tomorrow', 'In a few days', 'Next week'];
  static const _lines = [
    "Mostly. What's the other part?",
    'You were mostly happy for Maya. How is it sitting now?',
    "You said you'd help Maya pack. Have you two started?",
    'How are you feeling about Maya going?',
  ];
  static const _cues = [
    (54.9, 57.2),
    (57.6, 60.4),
    (60.8, 63.3),
    (63.7, null),
  ];

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    final film = FilmScope.of(context);
    var day = 0;
    for (final (i, x) in dayTimes.indexed) {
      if (film.time >= x - .4) day = i;
    }
    return _Still(
      pane: Pane.comeBack,
      title: 'Next time, it picks\nup the thread.',
      children: [
        Caption(
          child: Cue.up(54.84,
              child: Text('You can tap a day to see how it might go.',
                  style: lumenText(context))),
        ),
        const Spacer(),
        SizedBox(
          height: 322,
          child: OverflowBox(
            maxWidth: stageWidth,
            child: Stack(
              children: [
                Cue.fade(
                  54.64,
                  child: SizedBox(
                    key: spots.keys[Spot.sun],
                    width: stageWidth,
                    height: 266,
                    child: CustomPaint(painter: SkyPainter(film.time, colors)),
                  ),
                ),
                for (final (i, x) in const [16.0, 109.0, 201.0, 294.0].indexed)
                  Positioned(
                    left: x,
                    top: 266,
                    width: 92,
                    height: 44,
                    child: Cue.fade(
                      54.84,
                      child: Semantics(
                        button: true,
                        selected: i == day,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () => film.seek(dayTimes[i] + .7),
                          child: Center(
                            child: Text(
                              _days[i],
                              softWrap: false,
                              style: lumenText(
                                context,
                                size: 14,
                                color: i == day ? colors.ink : null,
                                weight: i == day ? FontWeight.w600 : null,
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
        ),
        Cue.up(
          54.84,
          child: LumenCard(
            radius: 20,
            minHeight: 124,
            padding: const EdgeInsets.fromLTRB(18, 18, 18, 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SpeakerLabel.lumen(bottom: 8),
                Stack(children: [
                  for (final (i, line) in _lines.indexed)
                    Cue.up(
                      _cues[i].$1,
                      until: _cues[i].$2,
                      child: Text(line,
                          style: _lumenStyle(context, size: 24)
                              .copyWith(height: 1.24)),
                    ),
                ]),
              ],
            ),
          ),
        ),
        const SizedBox(height: 28),
        Cue.up(
          66.1,
          child: Text(
            'When you open a new conversation,\n'
            'Lumen can pick up where you left off.\n'
            'It never messages you in between.',
            textAlign: TextAlign.center,
            style: lumenText(context, size: 14),
          ),
        ),
        const Spacer(),
      ],
    );
  }
}

class ForgetPane extends StatefulWidget {
  const ForgetPane({super.key, required this.spots, required this.onPrivacy});
  final Spots spots;
  final VoidCallback onPrivacy;

  @override
  State<ForgetPane> createState() => _ForgetPaneState();
}

class _ForgetPaneState extends State<ForgetPane> {
  bool _off = false;

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    final film = FilmScope.of(context);
    final t = film.time;
    // While the film plays, the switch turns itself on as Lumen names it.
    final off = _off || (film.playing && t >= 79.75 && t < 81.6);
    final note = lumenText(context, size: 14);
    return Stack(
      children: [
        _Still(
          pane: Pane.forget,
          title: 'It lets go\nwhen you ask.',
          children: [
            Caption(
              child: Stack(children: [
                Cue.up(68.77,
                    until: 75.95,
                    child: Text(
                        'What stays is up to you. If Maya became hard\n'
                        'to talk about, you could tap to let go.',
                        style: lumenText(context))),
                Cue.up(76.35,
                    child: Text(
                        'The rest of your story stays.\n'
                        "Maya's name is taken out of it.",
                        style: lumenText(context))),
              ]),
            ),
            const SizedBox(height: 24),
            Cue.up(
              69.17,
              child: Stack(children: [
                Cue.fade(0, until: 75.95, child: _maya(film)),
                Cue.up(76.25, child: _gone(context)),
              ]),
            ),
            const SizedBox(height: 12),
            Cue.up(68.89,
                child: _row(
                    _brooklyn,
                    'Brooklyn',
                    _swap('Where Maya is going.', 'Where someone is going.',
                        note))),
            Cue.up(69.01,
                child: _row(_packing, 'Packing',
                    Text('Something you offered to do.', style: note))),
            Cue.up(69.13,
                child: _row(
                    _mostly,
                    'Mostly happy',
                    _swap('How you feel about Maya leaving.',
                        'How you feel about someone leaving.', note))),
            const Spacer(),
            Cue.up(68.77, child: _offTheRecord(film, off)),
            const SizedBox(height: 8),
            Cue.up(
              68.97,
              child: Align(
                alignment: Alignment.centerLeft,
                child: Pressable(
                  onPressed: () {
                    film.hold();
                    widget.onPrivacy();
                  },
                  child: Container(
                    constraints: const BoxConstraints(minHeight: 44),
                    alignment: Alignment.centerLeft,
                    child: Text(
                      'How is this kept private?',
                      style: lumenText(context, size: 15, color: colors.ink)
                          .copyWith(
                        decoration: TextDecoration.underline,
                        decorationColor: colors.border,
                      ),
                    ),
                  ),
                ),
              ),
            ),
            const Spacer(),
          ],
        ),
        if (t > 71 && t < 77) ...[
          Positioned.fill(
            child: Cue.fade(71.65,
                until: 75.75,
                child: GestureDetector(
                  onTap: () => film.seek(70.8),
                  child: OverflowBox(
                    maxWidth: 2000,
                    maxHeight: 4000,
                    child: Container(color: const Color(0x7317100C)),
                  ),
                )),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: Cue.sheet(71.65, until: 75.75, child: _sheet(film)),
          ),
        ],
      ],
    );
  }

  Widget _swap(String before, String after, TextStyle style) => Stack(
        children: [
          Cue.fade(0, until: 76.15, child: Text(before, style: style)),
          Cue.fade(76.55, child: Text(after, style: style)),
        ],
      );

  Widget _row(Color color, String name, Widget note) => Container(
        constraints: const BoxConstraints(minHeight: 66),
        margin: const EdgeInsets.only(bottom: 4),
        padding: const EdgeInsets.symmetric(horizontal: 19),
        child: Row(children: [
          LightDot(size: 10, color: color),
          const SizedBox(width: 13),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [Text(name, style: _strong(context)), note],
            ),
          ),
        ]),
      );

  Widget _maya(FilmController film) {
    final colors = context.lumenColors;
    return Cue.press(
      71.1,
      child: Pulse(
        at: const [71.0],
        radius: 20,
        child: Pressable(
          onPressed: () => film.seek(73.05),
          child: Container(
            constraints: const BoxConstraints(minHeight: 92),
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
            decoration: BoxDecoration(
              color: colors.card,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: colors.ink),
              boxShadow: lumenCardShadow,
            ),
            child: Row(children: [
              const LightDot(size: 10, color: mayaColor),
              const SizedBox(width: 13),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Maya', style: _strong(context)),
                    Text(
                      'Moving to Brooklyn next month.\n'
                      'You said you would help her pack.',
                      style: lumenText(context, size: 14, height: 1.35),
                    ),
                  ],
                ),
              ),
              Icon(Icons.chevron_right_rounded, color: colors.mutedForeground),
            ]),
          ),
        ),
      ),
    );
  }

  Widget _gone(BuildContext context) => CustomPaint(
        painter: _DashedBorder(),
        child: Container(
          width: double.infinity,
          constraints: const BoxConstraints(minHeight: 92),
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.center,
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 10),
              Text('Maya is forgotten.', style: _strong(context)),
              Text("Lumen won't bring them up again.",
                  style: lumenText(context, size: 14, height: 1.4)),
            ],
          ),
        ),
      );

  Widget _offTheRecord(FilmController film, bool off) {
    final colors = context.lumenColors;
    return Semantics(
      toggled: off,
      label: 'Off the record',
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          film.hold();
          setState(() => _off = !off);
        },
        child: Container(
          decoration: BoxDecoration(
              border: Border(top: BorderSide(color: colors.border))),
          padding: const EdgeInsets.fromLTRB(2, 18, 2, 0),
          child: Row(children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Off the record', style: _strong(context)),
                  Text(
                    off
                        ? "Lumen won't save what you say while this is on. "
                            'Your voice still goes to Google so Lumen can '
                            'answer.'
                        : 'Lumen is keeping what matters.',
                    style: lumenText(context, size: 14, height: 1.4),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 14),
            Pulse(
              at: const [79.65],
              radius: 17,
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 200),
                width: 58,
                height: 34,
                padding: const EdgeInsets.all(4),
                alignment: off ? Alignment.centerRight : Alignment.centerLeft,
                decoration: BoxDecoration(
                  color: off ? colors.ink : colors.secondary,
                  borderRadius: BorderRadius.circular(17),
                  border: Border.all(color: off ? colors.ink : colors.border),
                ),
                child: LightPlace(
                  Spot.knob,
                  widget.spots,
                  child: LightDot(
                      size: 24, color: off ? colors.card : colors.amber),
                ),
              ),
            ),
          ]),
        ),
      ),
    );
  }

  Widget _sheet(FilmController film) {
    final colors = context.lumenColors;
    final body = lumenText(context, size: 15);
    Widget item(double at, String text) => Cue.up(
          at,
          child: Padding(
            padding: const EdgeInsets.only(bottom: 7),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 9, 11, 0),
                  child: LightDot(size: 5, color: colors.ink),
                ),
                Expanded(
                    child: Text(text,
                        style: lumenText(context,
                            height: 1.45, color: colors.ink))),
              ],
            ),
          ),
        );
    return Container(
      padding: const EdgeInsets.fromLTRB(24, 12, 24, 38),
      decoration: BoxDecoration(
        color: colors.paper,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Center(
            child: Container(
              width: 38,
              height: 5,
              margin: const EdgeInsets.only(bottom: 24),
              decoration: BoxDecoration(
                color: colors.border,
                borderRadius: BorderRadius.circular(3),
              ),
            ),
          ),
          Row(children: [
            const LightDot(size: 13, color: mayaColor),
            const SizedBox(width: 11),
            Text('Forget Maya?',
                style: lumenTitle(context).copyWith(fontSize: 32, height: 1.1)),
            const SizedBox(width: 11),
            const BetaBadge(),
          ]),
          const SizedBox(height: 20),
          Text('This will remove',
              style: lumenText(context,
                  size: 14,
                  height: 20 / 14,
                  weight: FontWeight.w600,
                  color: colors.ink)),
          const SizedBox(height: 10),
          item(73.15, 'Maya on your map, in 1 conversation'),
          item(73.5, '3 connections to other things'),
          item(73.85, 'The question Lumen would ask about Maya'),
          const SizedBox(height: 9),
          Text(
              'In your saved words, the name becomes “someone”. '
              "This can't be undone.",
              style: body),
          const SizedBox(height: 12),
          Text(
              "Lumen won't bring Maya up again, or add them back if you use "
              'that name later. A nickname can slip through.',
              style: body),
          const SizedBox(height: 24),
          Cue.press(
            75.4,
            child: Pulse(
              at: const [75.3],
              radius: 28,
              child: LumenButton(
                label: 'Forget Maya',
                kind: LumenButtonKind.danger,
                onPressed: () => film.settle(Pane.forget.rest),
              ),
            ),
          ),
          const SizedBox(height: 4),
          LumenLink(label: 'Cancel', onPressed: () => film.seek(70.8)),
        ],
      ),
    );
  }
}

class _DashedBorder extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..addRRect(RRect.fromRectAndRadius(
          Offset.zero & size, const Radius.circular(20)));
    final paint = Paint()
      ..color = const Color(0xFFC9BEB0)
      ..style = PaintingStyle.stroke;
    for (final m in path.computeMetrics()) {
      for (var d = 0.0; d < m.length; d += 8) {
        canvas.drawPath(m.extractPath(d, d + 4), paint);
      }
    }
  }

  @override
  bool shouldRepaint(_DashedBorder old) => false;
}

/// The dock under the "what if" panes: the microphone, then the keyboard.
class FilmDock extends StatelessWidget {
  const FilmDock({super.key, required this.spots});
  final Spots spots;

  @override
  Widget build(BuildContext context) {
    final t = FilmScope.of(context).time;
    if (t < 7 || t > 41) return const SizedBox.shrink();
    return ExcludeSemantics(
      child: Stack(children: [
        Cue.up(7.42, until: 31.3, child: _mic(context, t)),
        Cue.up(31.7, until: 37.84, child: _keyboard(context, t)),
      ]),
    );
  }

  Widget _mic(BuildContext context, double t) {
    final paused = t > 27.2 && t < 29.05;
    return DockCard(
      label: Text(paused ? 'Paused' : 'Listening'),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Icon(Icons.keyboard_outlined, size: 24),
          const SizedBox(width: 36),
          Cue.press(
            27.1,
            child: Pulse(
              at: const [27.1, 28.95],
              radius: 28,
              child: LightPlace(Spot.mic, spots, child: LumenMic(off: paused)),
            ),
          ),
          const SizedBox(width: 36),
          const Icon(Icons.hub_outlined, size: 24),
        ],
      ),
    );
  }

  Widget _keyboard(BuildContext context, double t) {
    final colors = context.lumenColors;
    final muted = t > 34.85;
    final typing = t > 35.35 && t < 36.4;
    return DockCard(
      gap: 12,
      label: Pulse(
        at: const [34.75],
        radius: 14,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(muted ? Icons.volume_off_outlined : Icons.volume_up_outlined,
                  size: 20, color: colors.mutedForeground),
              const SizedBox(width: 7),
              Text(muted ? 'Lumen is muted' : "Lumen's voice is on",
                  style: TextStyle(color: colors.mutedForeground)),
            ],
          ),
        ),
      ),
      child: Container(
        height: 48,
        padding: const EdgeInsets.only(left: 18, right: 6),
        decoration: BoxDecoration(
          color: const Color(0xFFF1EBE0),
          borderRadius: BorderRadius.circular(24),
        ),
        child: Row(children: [
          Expanded(
            child: typing
                ? SaidWords.even("I haven't told her that yet.",
                    at: 35.45,
                    gap: .13,
                    style: lumenText(context, color: colors.ink))
                : Text('Type to Lumen',
                    style: lumenText(context, color: const Color(0xFF6B5F55))),
          ),
          LightPlace(
            Spot.send,
            spots,
            child: Container(
              width: 36,
              height: 36,
              decoration:
                  BoxDecoration(color: colors.amber, shape: BoxShape.circle),
              child: const Icon(Icons.arrow_upward_rounded,
                  size: 20, color: Colors.white),
            ),
          ),
        ]),
      ),
    );
  }
}
