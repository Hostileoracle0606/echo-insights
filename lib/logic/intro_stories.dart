import 'package:flutter/foundation.dart';

import '../models/entity.dart';

/// One thing Lumen remembers from a made-up thought.
class IntroFact {
  final String name;
  final EntityType type;
  final String fact;
  const IntroFact(this.name, this.type, this.fact);
}

/// A made-up thought the person can pick, "say", and watch Lumen remember.
class IntroStory {
  final String chip;
  final String said;
  final String reply;
  final List<IntroFact> facts;

  /// How Lumen opens the next conversation, one line per stop in
  /// [introStops]. The first is the reply to what was said.
  final List<String> openings;

  const IntroStory({
    required this.chip,
    required this.said,
    required this.reply,
    required this.facts,
    required this.openings,
  });

  List<String> get words => said.split(RegExp(r'\s+'));
}

const introStops = ['Today', 'Tomorrow', 'In a few days', 'Next week'];

const introStories = <IntroStory>[
  IntroStory(
    chip: "Someone I love is moving away",
    said:
        "Maya's moving to Brooklyn next month. I said I'd help her pack, and I'm happy for her. Mostly.",
    reply: "Mostly. What's the other part?",
    facts: [
      IntroFact('Maya', EntityType.person,
          'Moving to Brooklyn next month. You said you would help her pack.'),
      IntroFact('Brooklyn', EntityType.place, 'Where Maya is going.'),
      IntroFact('Packing', EntityType.activity, 'Something you offered to do.'),
      IntroFact('Mostly happy', EntityType.emotion,
          'How you feel about Maya leaving.'),
    ],
    openings: [
      "Mostly. What's the other part?",
      "You were mostly happy for Maya. How is it sitting now?",
      "You said you'd help Maya pack. Have you two started?",
      "How are you feeling about Maya going?",
    ],
  ),
  IntroStory(
    chip: "Work is taking over",
    said:
        "The Atlas demo is Thursday and it's eaten every evening. Priya keeps covering for me, and I still haven't said thank you.",
    reply: "What would you want Priya to know?",
    facts: [
      IntroFact('Priya', EntityType.person,
          'Has been covering for you. You want to thank Priya.'),
      IntroFact('Atlas demo', EntityType.project,
          'Due Thursday. It has taken your evenings.'),
      IntroFact('Thursday', EntityType.event, 'The day of the Atlas demo.'),
      IntroFact('Evenings', EntityType.activity,
          'You have been losing them to work.'),
    ],
    openings: [
      "What would you want Priya to know?",
      "Did you find a moment to thank Priya?",
      "How did the Atlas demo go?",
      "Are you getting your evenings back?",
    ],
  ),
  IntroStory(
    chip: "I did something good for myself",
    said:
        "I ran by the river with Theo this morning, first time since spring. I'd forgotten how quiet my head gets.",
    reply: "What was it quiet of?",
    facts: [
      IntroFact('Theo', EntityType.person, 'Ran with you by the river.'),
      IntroFact('Running', EntityType.activity, 'Your first run since spring.'),
      IntroFact('The river', EntityType.place, 'Where you ran with Theo.'),
      IntroFact(
          'Quiet', EntityType.emotion, 'What running does for your head.'),
    ],
    openings: [
      "What was it quiet of?",
      "How did your legs feel after that run?",
      "You said running quiets your head. Have you been out again?",
      "Are you and Theo running together again?",
    ],
  ),
];

/// The introduction's state: which story, how much has been said, and what
/// the person has made Lumen forget.
class IntroState extends ChangeNotifier {
  IntroState([this._pick = 0]);

  int _pick;
  int _saidWords = 0;
  final Set<int> _removed = {};

  int get picked => _pick;
  IntroStory get story => introStories[_pick];
  int get saidWords => _saidWords;
  bool get finished => _saidWords >= story.words.length;
  Set<int> get removed => Set.unmodifiable(_removed);

  /// Choosing a story starts over: nothing said, nothing removed.
  void pick(int i) {
    _pick = i;
    _saidWords = 0;
    _removed.clear();
    notifyListeners();
  }

  void sayNext() {
    if (finished) return;
    _saidWords++;
    notifyListeners();
  }

  void resetTalk() {
    _saidWords = 0;
    notifyListeners();
  }

  /// Brings everything removed back, without telling listeners: for a scene
  /// that is going away and takes its changes with it.
  void restore() => _removed.clear();

  void remove(int i) {
    if (_removed.add(i)) notifyListeners();
  }

  /// The fact for node [i]. Once a person is removed, their name in the
  /// other facts becomes "someone". Whole names only, never parts of words.
  String factText(int i) {
    var text = story.facts[i].fact;
    for (final r in _removed) {
      final gone = story.facts[r];
      if (r == i || gone.type != EntityType.person) continue;
      text = text.replaceAll(
        RegExp(
            '(?<![\\p{L}\\p{N}])${RegExp.escape(gone.name)}(?![\\p{L}\\p{N}])',
            unicode: true),
        'someone',
      );
    }
    return text;
  }

  /// Index of the nearest of [introStops] for [t] from 0 to 1.
  static int stopFor(double t) =>
      (t.clamp(0.0, 1.0) * (introStops.length - 1)).round();
}
