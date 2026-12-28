import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/logic/next_questions.dart';
import 'package:lumen/models/entity.dart';
import 'package:lumen/models/journal_state.dart';
import 'package:lumen/models/relation.dart';

void main() {
  final start = DateTime.utc(2026, 12, 25);

  Entity topic(String name, List<String>? questions, {int minute = 0}) =>
      Entity(
        id: name.toLowerCase(),
        name: name,
        type: EntityType.other,
        metadata: const {},
        mentions: 1,
        firstSeen: start,
        lastSeen: start.add(Duration(minutes: minute)),
        questions: questions,
      );

  JournalState graph(List<Entity> topics, [List<Relation> links = const []]) =>
      JournalState(
        entries: const [],
        entities: {for (final t in topics) t.id: t},
        relations: {for (final l in links) l.id: l},
        followUps: const [],
      );

  final running = topic('Running', [
    'What keeps pulling you back to it?',
    'What does a good run give you?',
  ]);
  final maya = topic('Maya', ['What do you trust her with?'], minute: 5);
  final atlas =
      topic('Atlas', ['What would finishing it change for you?'], minute: 9);

  test('what they just mentioned comes first, then the latest others', () {
    final next = nextQuestions(graph([running, maya, atlas]),
        lastUserText: 'I went running again');
    expect(next['justMentioned'], [
      {'about': 'Running', 'questions': running.questions},
    ]);
    expect([for (final o in next['others'] as List) (o as Map)['about']],
        ['Atlas', 'Maya']);
  });

  test('a name only counts as a whole word', () {
    final art = topic('Art', ['What does making it do for you?']);
    final next = nextQuestions(graph([art]), lastUserText: 'I had a tart');
    expect(next.containsKey('justMentioned'), isFalse);
  });

  test('a question already asked, even reworded, is not offered again', () {
    final next = nextQuestions(
      graph([running]),
      lastUserText: 'I went running again',
      asked: ['So what keeps pulling you back to running?'],
    );
    expect((next['justMentioned'] as List).single['questions'],
        ['What does a good run give you?']);
  });

  test('a topic the user set aside is left out altogether', () {
    final next = nextQuestions(
      graph([maya, atlas]),
      lastUserText: 'anyway, Maya',
      setAside: ['How are things with Maya?'],
    );
    expect(next.toString(), isNot(contains('Maya')));
    expect(next['others'], hasLength(1));
  });

  test('two things that share a link but have none between them', () {
    Relation link(String a, String b) => Relation(
          id: '$a-$b',
          source: a,
          target: b,
          label: 'with',
          metadata: const {},
          createdAt: start,
        );
    final next = nextQuestions(
      graph([topic('Running', null), topic('Maya', null), topic('Atlas', null)],
          [link('running', 'maya'), link('maya', 'atlas')]),
      lastUserText: '',
    );
    expect((next['mayConnect'] as List).single,
        unorderedEquals(['Running', 'Atlas']));
  });

  test('nothing to ask is an empty answer', () {
    expect(nextQuestions(JournalState.empty(), lastUserText: 'hi there'),
        containsPair('instead', contains('real question of your own')));
  });

  test('a word or two in answer to Lumen gets no further question', () {
    Map<String, dynamic> after(String said, List<String> asked) =>
        nextQuestions(graph([running]), lastUserText: said, asked: asked);
    expect(after('Yeah.', ['Is it far?']),
        containsPair('instead', contains('no question')));
    expect(after('Running again', const []), contains('justMentioned'));
  });
}
