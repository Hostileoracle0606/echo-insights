import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/logic/intro_stories.dart';

void main() {
  test('three complete stories', () {
    expect(introStories, hasLength(3));
    for (final s in introStories) {
      expect(s.facts, hasLength(4));
      expect(s.openings, hasLength(introStops.length));
      expect(s.openings.first, s.reply);
    }
  });

  test('openings never say how long it has been', () {
    final claims = RegExp(r'yesterday|last (week|thursday|month)|month|ago',
        caseSensitive: false);
    for (final s in introStories) {
      for (final o in s.openings) {
        expect(o, isNot(matches(claims)));
      }
    }
  });

  test('forgetting a person changes the other facts; removing a thing does not',
      () {
    final s = IntroState()
      ..pick(0)
      ..remove(0); // Maya
    expect(s.factText(1), 'Where someone is going.');
    final t = IntroState()
      ..pick(0)
      ..remove(1); // Brooklyn
    expect(t.factText(0), introStories[0].facts[0].fact);
  });

  test('restore brings everything removed back', () {
    final s = IntroState()
      ..remove(0)
      ..remove(1);
    s.restore();
    expect(s.removed, isEmpty);
    expect(s.factText(1), introStories[0].facts[1].fact);
  });

  test('a removed name is matched whole, not inside other words', () {
    final s = IntroState()
      ..pick(1)
      ..remove(0); // Priya
    expect(s.factText(0), introStories[1].facts[0].fact); // own fact unchanged
    expect(s.factText(1), introStories[1].facts[1].fact);
  });

  test('picking another story starts over', () {
    final s = IntroState()
      ..sayNext()
      ..remove(0)
      ..pick(1);
    expect(s.saidWords, 0);
    expect(s.removed, isEmpty);
  });

  test('saying words one at a time until finished, then resetting', () {
    final s = IntroState();
    expect(s.finished, isFalse);
    for (var i = 0; i < s.story.words.length + 3; i++) {
      s.sayNext();
    }
    expect(s.saidWords, s.story.words.length);
    expect(s.finished, isTrue);
    s.resetTalk();
    expect(s.saidWords, 0);
  });

  test('nearest stop',
      () => expect([0.0, .2, .6, 1.0].map(IntroState.stopFor), [0, 1, 2, 3]));
}
