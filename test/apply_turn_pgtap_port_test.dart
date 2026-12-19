// LM-94: the pgTAP cases that exercised `commit_notebook`'s `applyTurn` path,
// translated to Dart one for one. Every test name starts with the pgTAP file's
// short id and the case's number (the table in
// docs/superpowers/plans/2026-12-lm-94-results.md maps each id to the
// original assertion, and lists the cases that are NOT ported and why).
//
//   NC  notebook_commit_test.sql          CQ  commit_null_questions_test.sql
//   MC  memory_control_test.sql           FP  forget_person_test.sql
//   FS  forget_scope_test.sql             FR  forget_residual_test.sql
//   FE  forget_everywhere_test.sql        F1  forget_everywhere_fix1_test.sql
//   RC  rpc_input_caps_test.sql           RR  reconcile_rpc_caps_test.sql
//
// The SQL tests built the change as JSON and read rows back with SELECT. Here
// the same JSON goes to `parseApplyTurn` and `applyTurnChange`, and the rows
// are read from the returned state. Ids in the fixtures are the old slugs on
// purpose: they are just strings to the rules, and they keep each case
// recognizable next to its pgTAP original.
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/logic/apply_turn.dart';
import 'package:lumen/logic/forget_redaction.dart';
import 'package:lumen/models/asked_question.dart';
import 'package:lumen/models/entity.dart';
import 'package:lumen/models/journal_state.dart';
import 'package:lumen/models/relation.dart';

final _t0 = DateTime.utc(2026, 8, 21);

Map<String, dynamic> ent(
  String id,
  String name,
  String type, {
  int mentions = 1,
  Object? description,
  Object? metadata,
  Object? questions = const [],
  bool omitQuestions = false,
}) =>
    {
      'id': id,
      'name': name,
      'type': type,
      'mentions': mentions,
      'metadata': metadata ?? <String, dynamic>{},
      if (description != null) 'description': description,
      if (!omitQuestions) 'questions': questions,
      'firstSeen': '2026-08-21T00:00:00Z',
      'lastSeen': '2026-08-21T00:00:00Z',
    };

Map<String, dynamic> rel(String id, String source, String target, String label,
        {Object? metadata}) =>
    {
      'id': id,
      'source': source,
      'target': target,
      'label': label,
      'metadata': metadata ?? <String, dynamic>{},
      'createdAt': '2026-08-21T00:00:00Z',
    };

Map<String, dynamic> turn({
  String text = 'x',
  List<String> entityIds = const [],
  List<String> relationIds = const [],
  List<Map<String, dynamic>>? entities,
  List<Map<String, dynamic>>? relations,
  Map<String, dynamic>? followUp,
  Object? askedQuestion,
}) =>
    {
      'kind': 'applyTurn',
      'entry': {
        'text': text,
        'entityIds': entityIds,
        'relationIds': relationIds,
      },
      if (entities != null) 'entities': entities,
      if (relations != null) 'relations': relations,
      if (followUp != null) 'followUp': followUp,
      if (askedQuestion != null) 'askedQuestion': askedQuestion,
    };

Entity row(String id, String name,
        {EntityType type = EntityType.person,
        int mentions = 1,
        String? description,
        String descriptionSource = 'extracted',
        Map<String, dynamic> metadata = const {},
        List<String>? questions}) =>
    Entity(
      id: id,
      name: name,
      type: type,
      description: description,
      descriptionSource: descriptionSource,
      metadata: metadata,
      mentions: mentions,
      firstSeen: _t0,
      lastSeen: _t0,
      questions: questions,
    );

JournalState notebook(
        {List<Entity> entities = const [], List<Relation> relations = const []}) =>
    JournalState(
      entries: const [],
      entities: {for (final e in entities) e.id: e},
      relations: {for (final r in relations) r.id: r},
      followUps: const [],
    );

AppliedTurn apply(
  Object? json, {
  JournalState? state,
  SuppressionRules rules = const SuppressionRules(),
  String? Function(String slug)? userDescription,
  List<AskedQuestion> asked = const [],
}) =>
    applyTurnChange(
      state: state ?? notebook(),
      change: parseApplyTurn(json, now: _t0),
      rules: rules,
      userDescription: userDescription,
      askedQuestions: asked,
      now: _t0,
    );

ForgetRedactor forgot(String id, List<String> names) =>
    ForgetRedactor()..add(id, names);

Matcher get invalid => throwsA(isA<InvalidChange>());

void main() {
  group('NC notebook_commit_test', () {
    final good = turn(
      text: 'Had coffee with Maya about Atlas.',
      entityIds: ['maya', 'atlas'],
      relationIds: ['maya__works_on__atlas'],
      entities: [
        ent('maya', 'Maya', 'person'),
        ent('atlas', 'Atlas', 'project'),
      ],
      relations: [rel('maya__works_on__atlas', 'maya', 'atlas', 'works_on')],
    );

    test('NC-1c a turn makes the entry a real (UUID) id on the phone', () {
      final out = apply(good);
      expect(
        out.change.entryId,
        matches(RegExp(
            r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$')),
      );
      expect(out.next.entries.single.id, out.change.entryId);
    });

    test('NC-1d successful turn: both entities inserted', () {
      expect(apply(good).next.entities.keys, unorderedEquals(['maya', 'atlas']));
    });

    test('NC-1e successful turn: relation inserted', () {
      expect(apply(good).next.relations.keys, ['maya__works_on__atlas']);
    });

    test('NC-1f successful turn: entry inserted', () {
      final out = apply(good);
      expect(out.next.entries, hasLength(1));
      expect(out.next.entries.single.text, 'Had coffee with Maya about Atlas.');
      expect(out.next.entries.single.entityIds, ['maya', 'atlas']);
      expect(out.next.entries.single.relationIds, ['maya__works_on__atlas']);
    });

    final badType = turn(
      text: 'x',
      entityIds: ['bad'],
      entities: [ent('bad', 'Bad', 'not_a_real_type')],
      relations: [],
    );

    test('NC-2a/2b rejected data: an invalid entity type is invalidChange', () {
      expect(() => apply(badType), invalid);
    });

    test('NC-2d rejected data: the bad row is never inserted', () {
      final before = apply(good).next;
      expect(() => apply(badType, state: before), invalid);
      // Nothing is returned, so the caller's rows are the rows it had.
      expect(before.entities.containsKey('bad'), isFalse);
    });
  });

  group('CQ commit_null_questions_test', () {
    final nullQuestions = turn(
      text: 'Met Priya about Atlas.',
      entityIds: ['atlas', 'priya_raman'],
      entities: [
        ent('atlas', 'Atlas', 'project', questions: null),
        ent('priya_raman', 'Priya Raman', 'person', questions: null),
      ],
      relations: [],
    );

    test('CQ-1a questions: null on every entity, as the app sends it: commits',
        () {
      expect(() => apply(nullQuestions), returnsNormally);
    });

    test('CQ-1b null questions: both entities inserted', () {
      expect(apply(nullQuestions).next.entities, hasLength(2));
    });

    test('CQ-1c null questions: stored as null', () {
      expect(apply(nullQuestions).next.entities['atlas']!.questions, isNull);
    });

    test('CQ-2a/2b null questions on update: commits, mentions updated', () {
      final first = apply(nullQuestions).next;
      final again = apply(
        turn(
          text: 'Atlas again.',
          entityIds: ['atlas'],
          entities: [ent('atlas', 'Atlas', 'project', mentions: 2, questions: null)],
          relations: [],
        ),
        state: first,
      );
      expect(again.next.entities['atlas']!.mentions, 2);
      expect(again.next.entities['atlas']!.questions, isNull);
    });

    test('CQ-3 a real questions array still lands', () {
      final out = apply(turn(
        text: 'Will Priya make it?',
        entityIds: ['priya_raman'],
        entities: [
          ent('priya_raman', 'Priya Raman', 'person',
              questions: ['Will Priya make the deadline?']),
        ],
        relations: [],
      ));
      expect(out.next.entities['priya_raman']!.questions,
          ['Will Priya make the deadline?']);
    });
  });

  group('MC memory_control_test (the apply-turn cases)', () {
    final maya = row('maya',
        'Maya',
        description: 'My closest friend from college.',
        descriptionSource: 'user');

    test('MC-3a kept description: the turn commits', () {
      expect(
        () => apply(
          turn(
            text: 'Saw Maya again.',
            entityIds: ['maya'],
            entities: [
              ent('maya', 'Maya', 'person',
                  description: 'Extractor rewrite.', mentions: 5)
            ],
            relations: [],
          ),
          state: notebook(entities: [maya]),
        ),
        returnsNormally,
      );
    });

    AppliedTurn rewrite() => apply(
          turn(
            text: 'Saw Maya again.',
            entityIds: ['maya'],
            entities: [
              ent('maya', 'Maya', 'person',
                  description: 'Extractor rewrite.', mentions: 5)
            ],
            relations: [],
          ),
          state: notebook(entities: [maya]),
        );

    test('MC-3b kept description: the user\'s text survives a new extracted '
        'description', () {
      expect(rewrite().next.entities['maya']!.description,
          'My closest friend from college.');
    });

    test('MC-3c kept description: the upsert never changes description_source',
        () {
      expect(rewrite().next.entities['maya']!.descriptionSource, 'user');
    });

    test('MC-3d kept description: the rest of the row still updates', () {
      expect(rewrite().next.entities['maya']!.mentions, 5);
    });

    AppliedTurn inherit() => apply(
          turn(
            text: 'Maya, in a new conversation.',
            entityIds: ['maya'],
            entities: [
              ent('maya', 'Maya', 'person', description: 'Fresh extraction.')
            ],
            relations: [],
          ),
          // The phone's lookup of what the user wrote about this name in
          // another notebook (the SQL read `entities` of the same user).
          userDescription: (slug) =>
              slug == 'maya' ? 'My closest friend from college.' : null,
        );

    test('MC-3e inherit: the first turn in a new notebook commits', () {
      expect(inherit().next.entities, hasLength(1));
    });

    test('MC-3f inherit: a new notebook\'s first row copies the user\'s '
        'description', () {
      expect(inherit().next.entities['maya']!.description,
          'My closest friend from college.');
    });

    test('MC-3g inherit: and is marked user-written', () {
      expect(inherit().next.entities['maya']!.descriptionSource, 'user');
    });
  });

  group('FP forget_person_test (the apply-turn cases)', () {
    final priyaForgotten = SuppressionRules(forgotten: forgot('priya', ['Priya']));
    final later = turn(
      text: 'Priya called Maya.',
      entityIds: ['priya', 'maya'],
      relationIds: ['priya__called__maya'],
      entities: [
        ent('priya', 'Priya', 'person'),
        ent('maya', 'Maya', 'person', mentions: 2),
      ],
      relations: [rel('priya__called__maya', 'priya', 'maya', 'called')],
    );

    test('FP-1 later turn: still commits', () {
      expect(() => apply(later, rules: priyaForgotten), returnsNormally);
    });

    test('FP-2 later turn: Priya is not recreated', () {
      expect(apply(later, rules: priyaForgotten).next.entities.containsKey('priya'),
          isFalse);
    });

    test('FP-3 later turn: the rest of it is stored', () {
      final out = apply(later, rules: priyaForgotten);
      expect(out.next.entities.containsKey('maya'), isTrue);
      expect(out.next.relations, isEmpty);
    });
  });

  group('FS forget_scope_test (the commit cases)', () {
    final mayaForgotten =
        SuppressionRules(forgotten: forgot('maya-chen', ['Maya Chen']));
    Map<String, dynamic> withMaya() => turn(
          text: 'I called Maya Chen.',
          entityIds: ['maya-chen', 'ravi'],
          entities: [
            ent('maya-chen', 'Maya Chen', 'person'),
            ent('ravi', 'Ravi', 'person',
                description: 'Knows Maya Chen.',
                metadata: {'via': 'Maya Chen'},
                questions: ['Did Maya Chen call?']),
          ],
          relations: [
            rel('ravi__met__ravi', 'ravi', 'ravi', 'met',
                metadata: {'note': 'with Maya Chen'}),
          ],
          followUp: {
            'question': 'How did the call with Maya Chen go?',
            'reason': '',
            'targetEntityIds': <String>[],
          },
          askedQuestion: {
            'question': 'Was Maya Chen there?',
            'targetEntityIds': <String>[],
          },
        );

    test('FS-1 commit: the turn commits', () {
      expect(() => apply(withMaya(), rules: mayaForgotten), returnsNormally);
    });

    test('FS-2 commit: names the id it dropped', () {
      expect(apply(withMaya(), rules: mayaForgotten).suppressedIds, ['maya-chen']);
    });

    test('FS-3 commit: the person stays gone', () {
      expect(
          apply(withMaya(), rules: mayaForgotten)
              .next
              .entities
              .containsKey('maya-chen'),
          isFalse);
    });

    test('FS-4 commit: a follow-up naming them is dropped', () {
      final out = apply(withMaya(), rules: mayaForgotten);
      expect(out.next.followUps, isEmpty);
      expect(out.change.followUp, isNull);
    });

    test('FS-5/6 commit: a follow-up targeting them commits, and is dropped',
        () {
      final out = apply(
        turn(followUp: {
          'question': 'How is she?',
          'reason': '',
          'targetEntityIds': ['maya-chen'],
        }),
        rules: mayaForgotten,
      );
      expect(out.next.followUps, isEmpty);
    });

    test('FS-7 a re-mention does not recreate them (Cyrillic)', () {
      final out = apply(
        turn(entities: [ent('иван', 'Иван', 'person')]),
        rules: SuppressionRules(forgotten: forgot('иван', ['Иван'])),
      );
      expect(out.suppressedIds, ['иван']);
      expect(out.next.entities, isEmpty);
    });
  });

  group('FR forget_residual_test (the commit cases)', () {
    final mayaForgotten =
        SuppressionRules(forgotten: forgot('maya-chen', ['Maya Chen']));
    final ravi = row('ravi', 'Ravi');

    AppliedTurn r1() => apply(
          turn(
            entities: [
              ent('ravi', 'Ravi', 'person', metadata: {
                'id': 'Maya Chen',
                'kind': 'Maya Chen',
                'type': "Maya Chen's friend",
              }),
            ],
            relations: [
              rel('ravi__met__ravi', 'ravi', 'ravi', 'met',
                  metadata: {'mode': 'Maya Chen'}),
            ],
          ),
          state: notebook(entities: [ravi]),
          rules: mayaForgotten,
        );

    test('FR-1 R1 commit: goes through', () {
      expect(r1, returnsNormally);
    });

    test('FR-2 R1 commit: entity metadata, whatever its key', () {
      expect(r1().next.entities['ravi']!.metadata,
          {'id': 'someone', 'kind': 'someone', 'type': "someone's friend"});
    });

    test('FR-3 R1 commit: relation metadata, whatever its key', () {
      expect(r1().next.relations['ravi__met__ravi']!.metadata['mode'], 'someone');
    });

    test("FR-4 R1 commit: the entity's own type is structural", () {
      expect(r1().next.entities['ravi']!.type, EntityType.person);
    });

    // R3: the same person under another client's id.
    final threeForgotten = SuppressionRules(
      forgotten: ForgetRedactor()
        ..add('андреи', ['Андрей'])
        ..add('nguyen', ['Nguyễn'])
        ..add('김민수', ['김민수']),
    );
    AppliedTurn r3() => apply(
          turn(
            entityIds: ['андрей', 'nguy-n', '김민수', 'lee'],
            relationIds: ['lee__knows__андрей'],
            entities: [
              ent('андрей', 'Андрей', 'person'),
              ent('nguy-n', 'Nguyễn', 'person'),
              ent('김민수', '김민수', 'person'),
              ent('lee', 'Lee', 'person', mentions: 2),
            ],
            relations: [rel('lee__knows__андрей', 'lee', 'андрей', 'knows')],
          ),
          state: notebook(entities: [row('lee', 'Lee')]),
          rules: threeForgotten,
        );

    test('FR-5 R3: the turn still commits', () {
      expect(r3, returnsNormally);
    });

    test('FR-6 R3: none of the three is recreated', () {
      expect(r3().next.entities.keys.toSet(), {'lee'});
    });

    test('FR-7 R3: and no entity called someone', () {
      expect(r3().next.entities.values.where((e) => e.name == 'someone'), isEmpty);
    });

    test('FR-8 R3: the bystander is updated', () {
      expect(r3().next.entities['lee']!.mentions, 2);
    });

    test('FR-9 R3: a relation to them is dropped', () {
      expect(r3().next.relations.containsKey('lee__knows__андрей'), isFalse);
    });

    test('FR-10 R3: and their ids leave the entry', () {
      expect(r3().next.entries.single.entityIds, ['lee']);
    });

    test('FR-11 R3: the device is told', () {
      expect(r3().suppressedIds,
          containsAll(['андрей', 'nguy-n', '김민수']));
    });

    test('FR-12 R3: that id stays out, under any name', () {
      final out = apply(
        turn(entities: [ent('андрей', 'Андрюша', 'person')]),
        rules: threeForgotten,
      );
      expect(out.suppressedIds, ['андрей']);
      expect(out.next.entities, isEmpty);
    });
  });

  group('FE forget_everywhere_test (the commit cases)', () {
    // The SQL renamed ids that spelled "Dana Whit" (dana-whit-park became
    // someone-park). Ids are random now and never spell a name, so nothing is
    // renamed; what remains of the case is: she is dropped, what names her is
    // redacted, a relation to her is dropped, the rest is kept as sent.
    final danaForgotten =
        SuppressionRules(forgotten: forgot('dana-whit', ['Dana Whit']));
    AppliedTurn dana() => apply(
          turn(
            text: 'Dana Whit Park opened. Dana Whit Foundation paid. Dana Whit came.',
            entityIds: ['dana-whit-park', 'dana-whit-foundation', 'dana-whit'],
            relationIds: [
              'dana-whit-foundation__funds__dana-whit-park',
              'dana-whit__visited__dana-whit-park',
            ],
            entities: [
              ent('dana-whit-park', 'Dana Whit Park', 'place'),
              ent('dana-whit-foundation', 'Dana Whit Foundation', 'organization',
                  mentions: 2),
              ent('dana-whit', 'Dana Whit', 'person'),
            ],
            relations: [
              rel('dana-whit-foundation__funds__dana-whit-park',
                  'dana-whit-foundation', 'dana-whit-park', 'funds'),
              rel('dana-whit__visited__dana-whit-park', 'dana-whit',
                  'dana-whit-park', 'visited'),
            ],
            askedQuestion: {
              'question': 'Did you go to the park?',
              'targetEntityIds': ['dana-whit-park'],
            },
          ),
          state: notebook(entities: [row('lena', 'Lena')]),
          rules: danaForgotten,
        );

    test('FE-1 commit: lands', () {
      expect(dana, returnsNormally);
    });

    test('FE-2 commit: the device is told which of its ids are gone', () {
      // Only her own id now: the park and the foundation keep theirs.
      expect(dana().suppressedIds, ['dana-whit']);
    });

    test('FE-3 commit: the park and foundation are stored with her name '
        'redacted; she is not stored', () {
      final names = {
        for (final e in dana().next.entities.values) e.id: e.name,
      };
      expect(names, {
        'lena': 'Lena',
        'dana-whit-park': 'someone Park',
        'dana-whit-foundation': 'someone Foundation',
      });
    });

    test('FE-4 commit: a relation between the other two is kept; hers is '
        'dropped', () {
      expect(dana().next.relations.keys,
          ['dana-whit-foundation__funds__dana-whit-park']);
    });

    test('FE-5 commit: the entry points at the ids that remain', () {
      expect(dana().next.entries.single.entityIds,
          ['dana-whit-park', 'dana-whit-foundation']);
    });

    test('FE-7 commit: an asked question keeps pointing at the park', () {
      expect(dana().askedQuestions.single.targetEntityIds, ['dana-whit-park']);
    });
  });

  group('F1 forget_everywhere_fix1_test (the commit cases)', () {
    // "Grace" and "Mark" and "Will" forgotten: a capitalized single word is
    // matched, a lowercase concept that contains the word is not.
    final fix1 = SuppressionRules(
      forgotten: ForgetRedactor()
        ..add('will', ['Will'])
        ..add('grace', ['Grace'])
        ..add('mark', ['Mark']),
    );
    AppliedTurn run() => apply(
          turn(
            text: 'Grace period ends. Mark Down Street. Will power helps.',
            entityIds: ['grace-period', 'mark-down-street', 'will-power'],
            entities: [
              ent('grace-period', 'grace period', 'concept', mentions: 2),
              ent('mark-down-street', 'Mark Down Street', 'place'),
              ent('will-power', 'will power', 'concept', mentions: 2),
            ],
            relations: [],
          ),
          rules: fix1,
        );

    test('F1-1 commit: lands', () {
      expect(run, returnsNormally);
    });

    test('F1-2 commit: only the entity whose capitalized name is theirs has '
        'its name redacted (the id is not renamed any more)', () {
      final names = {for (final e in run().next.entities.values) e.id: e.name};
      expect(names['mark-down-street'], 'someone Down Street');
      expect(names['grace-period'], 'grace period');
      expect(names['will-power'], 'will power');
      expect(run().suppressedIds, isEmpty);
    });

    test('F1-4 commit: grace-period keeps its id and its mentions', () {
      expect(run().next.entities['grace-period']!.mentions, 2);
    });
  });

  group('RC rpc_input_caps_test (the commit cases)', () {
    Map<String, dynamic> one(Map<String, dynamic> e) => turn(
          text: 'x',
          entityIds: [e['id'] as String],
          entities: [e],
          relations: [],
        );
    Map<String, dynamic> e1(String name,
            {String description = 'd', Object? questions = const []}) =>
        ent('e1', name, 'person', description: description, questions: questions);

    test('RC-1 commit: entity at every limit is accepted', () {
      expect(
        () => apply(one(e1('n' * 200,
            description: 'd' * 2000,
            questions: List.filled(20, 'q' * 500)))),
        returnsNormally,
      );
    });

    test('RC-2 commit: a 201-char entity name refused', () {
      expect(() => apply(one(e1('n' * 201))), invalid);
    });

    test('RC-3 commit: a 2001-char description refused', () {
      expect(() => apply(one(e1('n', description: 'd' * 2001))), invalid);
    });

    test('RC-4 commit: 21 entity questions refused', () {
      expect(() => apply(one(e1('n', questions: List.filled(21, 'q')))), invalid);
    });

    test('RC-5 commit: a 501-char question refused', () {
      expect(() => apply(one(e1('n', questions: ['q' * 501]))), invalid);
    });

    test('RC-6 commit: a non-string question refused', () {
      expect(() => apply(one(e1('n', questions: [1]))), invalid);
    });

    test('RC-7 commit: entities that is not an array refused', () {
      expect(
        () => apply({
          'kind': 'applyTurn',
          'entry': {'text': 'x'},
          'entities': {'a': 1},
        }),
        invalid,
      );
    });

    test('RC-8 commit: a non-object change refused', () {
      expect(() => apply([1]), invalid);
    });

    test('RC-11 commit: a 201-char relation label refused', () {
      expect(
        () => apply(turn(
          relations: [rel('r', 'a', 'b', 'l' * 201)],
        )),
        invalid,
      );
    });

    test('RC-12 commit: a 1001-char follow-up question refused', () {
      expect(
        () => apply(turn(followUp: {'question': 'q' * 1001})),
        invalid,
      );
    });

    test('RC-13 commit: a non-object askedQuestion refused', () {
      expect(() => apply(turn(askedQuestion: 'oops')), invalid);
    });

    test('RC-14 commit: a null change is invalidChange, not an error', () {
      expect(() => apply(null), invalid);
    });
  });

  group('RR reconcile_rpc_caps_test (the commit cases)', () {
    Map<String, dynamic> person(String name) => turn(
          text: 'hello',
          entityIds: ['priya-shah'],
          entities: [
            ent('priya-shah', name, 'person', description: 'd')
          ],
          relations: [],
        );

    test('RR-1 commit: an over-long name is still refused', () {
      expect(() => apply(person('n' * 201)), invalid);
    });

    test('RR-2 commit: a forgotten person\'s turn still commits (and drops them)',
        () {
      final out = apply(person('Priya Shah'),
          rules: SuppressionRules(
              forgotten: forgot('priya-shah', ['Priya Shah'])));
      expect(out.next.entities, isEmpty);
    });
  });

  group('behaviour the SQL had that the cases above do not name', () {
    test('an entry text over 8000 characters is refused, and a blank one', () {
      expect(() => apply(turn(text: 'x' * 8001)), invalid);
      expect(() => apply(turn(text: '   ')), invalid);
    });

    test('more than 50 entities in one turn is refused', () {
      expect(
        () => apply(turn(entities: [
          for (var i = 0; i < 51; i++) ent('e$i', 'Name $i', 'person'),
        ])),
        invalid,
      );
    });

    test('a relation whose end is neither in the turn nor the notebook is '
        'refused', () {
      expect(
        () => apply(turn(relations: [rel('r', 'a', 'b', 'knows')])),
        invalid,
      );
    });

    test('an entry that names an unknown entity or relation is refused', () {
      expect(() => apply(turn(entityIds: ['ghost'])), invalid);
      expect(() => apply(turn(relationIds: ['ghost'])), invalid);
    });

    test('a relation may end at an entity from an earlier turn', () {
      final out = apply(
        turn(
          entityIds: ['maya'],
          relationIds: ['r1'],
          entities: [ent('maya', 'Maya', 'person')],
          relations: [rel('r1', 'maya', 'atlas', 'works_on')],
        ),
        state: notebook(entities: [row('atlas', 'Atlas', type: EntityType.project)]),
      );
      expect(out.next.relations.keys, ['r1']);
    });

    test('an existing relation keeps its ends and label; metadata and the '
        'supersede state follow the new row', () {
      final existing = Relation(
        id: 'r1',
        source: 'maya',
        target: 'atlas',
        label: 'works_on',
        metadata: const {'since': '2025'},
        createdAt: _t0,
        supersededAt: _t0,
      );
      final out = apply(
        turn(
          relations: [
            rel('r1', 'atlas', 'maya', 'changed', metadata: {'since': '2026'}),
          ],
        ),
        state: notebook(
          entities: [row('maya', 'Maya'), row('atlas', 'Atlas')],
          relations: [existing],
        ),
      );
      final r = out.next.relations['r1']!;
      expect([r.source, r.target, r.label], ['maya', 'atlas', 'works_on']);
      expect(r.metadata, {'since': '2026'});
      expect(r.supersededAt, isNull);
    });

    test('a follow-up needs a question', () {
      expect(() => apply(turn(followUp: {'question': ''})), invalid);
      expect(() => apply(turn(askedQuestion: {'question': ''})), invalid);
    });

    test('asked questions are trimmed to the newest 30', () {
      final old = [
        for (var i = 0; i < 30; i++)
          AskedQuestion(
            id: 'q$i',
            question: 'Question $i?',
            targetEntityIds: const [],
            askedAt: _t0.subtract(Duration(days: i + 1)),
          ),
      ];
      final out = apply(
        turn(askedQuestion: {'question': 'Newest?', 'targetEntityIds': <String>[]}),
        asked: old,
      );
      expect(out.askedQuestions, hasLength(30));
      expect(out.askedQuestions.first.question, 'Newest?');
      expect(out.change.deleteAskedQuestionIds, ['q29']);
    });

    test('the change carries the ids and the time the server used to make', () {
      final out = apply(turn(
        followUp: {'question': 'And then?', 'reason': 'r', 'targetEntityIds': <String>[]},
        askedQuestion: {'question': 'Why?', 'targetEntityIds': <String>[]},
      ));
      expect(out.change.entryId, isNotNull);
      expect(out.change.followUpId, isNotNull);
      expect(out.change.askedQuestionId, isNotNull);
      expect(out.change.createdAt, _t0);
      expect(out.next.followUps.single.id, out.change.followUpId);
    });

    test('removed (not forgotten) names are dropped by the slug of the name',
        () {
      final out = apply(
        turn(entities: [ent('new-random-id', 'Work Friend', 'person')]),
        rules: const SuppressionRules(suppressed: {'work-friend'}),
      );
      expect(out.next.entities, isEmpty);
      expect(out.suppressedIds, ['new-random-id']);
    });
  });
}
