// Review fix B3/B4: a prepared commit that names a forgotten person anywhere
// (entry text, follow-up or question text, target ids, entry links) must be
// found, so it can be dropped and prepared again under the armed redactor.
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/logic/forget_redaction.dart';
import 'package:lumen/logic/prepared_naming.dart';
import 'package:lumen/models/entity.dart';
import 'package:lumen/services/notebook_commit_service.dart';

ApplyTurnChange _change({
  String text = 'We talked about the weather.',
  List<String> entityIds = const [],
  List<String> relationIds = const [],
  FollowUpContent? followUp,
  AskedQuestionContent? asked,
  List<Entity> entities = const [],
}) =>
    ApplyTurnChange(
      entryText: text,
      entryEntityIds: entityIds,
      entryRelationIds: relationIds,
      entities: entities,
      relations: const [],
      followUp: followUp,
      askedQuestion: asked,
    );

void main() {
  final forgotten = ForgetRedactor()..add('priya-sharma', ['Priya Sharma']);

  test('a clean change is left alone', () {
    expect(preparedNamesForgotten(_change(), forgotten), isFalse);
  });

  test('the entry text', () {
    expect(preparedNamesForgotten(_change(text: 'I saw Priya Sharma.'), forgotten), isTrue);
  });

  test('a follow-up or a question that names her, or targets her id', () {
    expect(
        preparedNamesForgotten(
            _change(
                followUp: const FollowUpContent(
                    question: 'How is Priya Sharma?', reason: '', targetEntityIds: [])),
            forgotten),
        isTrue);
    expect(
        preparedNamesForgotten(
            _change(
                asked: const AskedQuestionContent(
                    question: 'And her sister?', targetEntityIds: ['priya-sharma'])),
            forgotten),
        isTrue);
    expect(
        preparedNamesForgotten(
            _change(
                followUp: const FollowUpContent(
                    question: 'And the move?', reason: 'came up', targetEntityIds: ['priya-sharma'])),
            forgotten),
        isTrue);
  });

  test('the entry\'s links: an entity id or a relation id made from her slug',
      () {
    expect(preparedNamesForgotten(_change(entityIds: ['lisbon', 'priya-sharma']), forgotten), isTrue);
    expect(
        preparedNamesForgotten(
            _change(relationIds: ['priya-sharma__lives_in__lisbon']), forgotten),
        isTrue);
    expect(preparedNamesForgotten(_change(entityIds: ['lisbon']), forgotten), isFalse);
  });

  test('nothing is forgotten: nothing is named', () {
    expect(
        preparedNamesForgotten(_change(text: 'I saw Priya Sharma.'), ForgetRedactor()),
        isFalse);
  });

  group('R34: a one-word forgotten name does not make a commit drop', () {
    final oneWord = ForgetRedactor()..add('will', ['Will']);
    test('its name in the words, the question, the ids and the links', () {
      expect(preparedNamesForgotten(_change(text: 'I will go and see Will.'), oneWord), isFalse);
      expect(
          preparedNamesForgotten(
              _change(
                  followUp: const FollowUpContent(
                      question: 'How is Will?', reason: '', targetEntityIds: ['will'])),
              oneWord),
          isFalse);
      expect(preparedNamesForgotten(_change(entityIds: ['will']), oneWord), isFalse);
      expect(preparedNamesForgotten(_change(relationIds: ['will__knows__lisbon']), oneWord), isFalse);
    });
    test('a two-word name still does', () {
      final both = ForgetRedactor()
        ..add('will', ['Will'])
        ..add('will-smith', ['Will Smith']);
      expect(preparedNamesForgotten(_change(text: 'I met Will Smith.'), both), isTrue);
      expect(preparedNamesForgotten(_change(entityIds: ['will-smith']), both), isTrue);
    });
  });

  group('words that are stored (R34)', () {
    test('a name of two or more words is replaced, a one-word name is not',
        () {
      final r = ForgetRedactor()
        ..add('maya-chen', ['Maya Chen'])
        ..add('will', ['Will']);
      expect(r.redactSaved('Maya Chen said Will can go.'),
          'someone said Will can go.');
      expect(r.redact('Maya Chen said Will can go.'),
          'someone said someone can go.',
          reason: 'what Lumen reads still loses both');
      expect(ForgetRedactor().redactSaved('Maya Chen'), 'Maya Chen');
    });
  });
}
