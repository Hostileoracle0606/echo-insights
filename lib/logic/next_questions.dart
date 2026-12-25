import '../models/entity.dart';
import '../models/journal_state.dart';
import 'agenda.dart';

const _maxPerTopic = 3;
const _maxOthers = 3;
const _maxPairs = 2;
const _shortAnswer = {
  'nothingToAsk': true,
  'instead': 'Reply with a few warm words and no question.',
};

/// Also what a slow or failed extraction leaves: Lumen can still ask.
const _nothingYet = {
  'nothingToAsk': true,
  'instead': 'Just respond, or ask one real question of your own about what '
      'they just said.',
};

/// What Lumen could ask next, for its get_questions tool, best first: the
/// open questions about what the user just mentioned, then those about the
/// other things in this conversation (latest first), then pairs of things
/// that may be connected. Questions Lumen already [asked] are left out, and
/// so is anything named in a topic the user [setAside]. A one- or two-word
/// answer to Lumen ("yeah", "gratifying") gets none: it is not an invitation
/// to be asked again. Always says so when there is nothing to ask.
Map<String, dynamic> nextQuestions(
  JournalState state, {
  required String lastUserText,
  Iterable<String> asked = const [],
  Iterable<String> setAside = const [],
}) {
  final said = lastUserText.trim();
  if (asked.isNotEmpty &&
      said.isNotEmpty &&
      said.split(RegExp(r'\s+')).length <= 2) {
    return _shortAnswer;
  }
  final askedWords = [for (final line in asked) _words(line)];
  final aside = setAside.join('\n');
  bool dropped(String name) => _names(aside, name);

  List<String> open(Entity entity) => [
        for (final question in entity.questions ?? const <String>[])
          if (!_alreadyAsked(_words(question), askedWords)) question,
      ].take(_maxPerTopic).toList();

  final topics = [
    for (final entity in state.entities.values)
      if (!dropped(entity.name)) (entity: entity, questions: open(entity))
  ]
    ..removeWhere((topic) => topic.questions.isEmpty)
    ..sort((a, b) => b.entity.lastSeen.compareTo(a.entity.lastSeen));
  bool current(Entity entity) => _names(lastUserText, entity.name);

  final justMentioned = [
    for (final topic in topics)
      if (current(topic.entity))
        {'about': topic.entity.name, 'questions': topic.questions},
  ];
  final others = [
    for (final topic in topics)
      if (!current(topic.entity))
        {'about': topic.entity.name, 'question': topic.questions.first},
  ].take(_maxOthers).toList();
  final pairs = [
    for (final (a, b) in buildAgenda(state).bridgeCandidates)
      if (!dropped(a) && !dropped(b)) [a, b],
  ].take(_maxPairs).toList();

  if (justMentioned.isEmpty && others.isEmpty && pairs.isEmpty) {
    return _nothingYet;
  }
  return {
    if (justMentioned.isNotEmpty) 'justMentioned': justMentioned,
    if (others.isNotEmpty) 'others': others,
    if (pairs.isNotEmpty) 'mayConnect': pairs,
  };
}

bool _names(String text, String name) => RegExp(
      '(?<![a-z0-9])${RegExp.escape(name.toLowerCase())}(?![a-z0-9])',
    ).hasMatch(text.toLowerCase());

const _common = {
  'a', 'an', 'the', 'and', 'or', 'of', 'to', 'in', 'on', 'at', 'for', 'with',
  'about', 'is', 'are', 'was', 'were', 'be', 'do', 'does', 'did', 'has',
  'have', 'you', 'your', 'it', 'its', 'that', 'this', 'what', 'whats', 'how',
  'hows', 'when', 'where', 'who', 'why', 'would', 'could', //
};

Set<String> _words(String text) => text
    .toLowerCase()
    .replaceAll(RegExp("['’]"), '')
    .split(RegExp('[^a-z0-9]+'))
    .where((word) => word.isNotEmpty && !_common.contains(word))
    .toSet();

/// Lumen words a question its own way, so most of the words that carry it
/// are enough to call it asked.
bool _alreadyAsked(Set<String> question, List<Set<String>> asked) =>
    question.isNotEmpty &&
    asked.any(
        (line) => question.intersection(line).length / question.length >= 0.6);
