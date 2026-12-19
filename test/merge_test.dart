import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/logic/merge.dart';
import 'package:lumen/models/entity.dart';
import 'package:lumen/models/graph_patch.dart';
import 'package:lumen/models/journal_entry.dart';
import 'package:lumen/models/journal_state.dart';
import 'package:lumen/models/relation.dart';

/// LM-94: ids are random, so a test finds a row by its name.
Entity named(JournalState state, String name) =>
    state.entities.values.singleWhere((e) => e.name == name);

Relation relationBetween(JournalState state, String source, String target) {
  final from = named(state, source).id;
  final to = named(state, target).id;
  return state.relations.values
      .singleWhere((r) => r.source == from && r.target == to);
}

void main() {
  test('a relation endpoint the patch does not declare is declared', () {
    final result = merge(
      JournalState.empty(),
      'My knee is sore, and Tobias says I should rest.',
      const GraphPatch(
        entities: [EntityPatch(name: 'Tobias Wren', type: EntityType.person)],
        relations: [
          RelationPatch(
              source: 'Tobias Wren', target: 'Knee', label: 'advised rest for'),
        ],
        supersedes: [],
      ),
      // Production (prepareTurnCommit) merges with readable ids; with random
      // ids and no earlier-session entity an undeclared end is skipped.
      readableIds: true,
    );
    final declared = result.change.entities.map((e) => e.id).toSet();
    for (final r in result.change.relations) {
      expect(declared, containsAll([r.source, r.target]));
    }
    final knee = result.next.entities['knee']!;
    expect(knee.name, 'Knee');
    expect(knee.type, EntityType.other);
    expect(knee.mentions, 1);
    expect(result.change.entryEntityIds, contains('knee'));
  });

  test('an undeclared endpoint the user removed is still skipped', () {
    final result = merge(
      JournalState.empty(),
      'Tobias asked about the shed.',
      const GraphPatch(
        entities: [EntityPatch(name: 'Tobias Wren', type: EntityType.person)],
        relations: [
          RelationPatch(
              source: 'Tobias Wren', target: 'Allotment Shed', label: 'asked_about'),
        ],
        supersedes: [],
      ),
      suppressed: {'allotment-shed'},
      readableIds: true,
    );
    expect(result.next.entities.containsKey('allotment-shed'), isFalse);
    expect(result.change.relations, isEmpty);
  });

  test('new entity appears and re-mention increments', () {
    final first = merge(
      JournalState.empty(),
      'Maya joined Atlas.',
      const GraphPatch(
        entities: [EntityPatch(name: 'Maya', type: EntityType.person)],
        relations: [],
        supersedes: [],
      ),
    ).next;

    expect(named(first, 'Maya').mentions, 1);

    final second = merge(
      first,
      'Maya followed up.',
      const GraphPatch(
        entities: [EntityPatch(name: 'Maya', type: EntityType.person)],
        relations: [],
        supersedes: [],
      ),
    ).next;

    expect(named(second, 'Maya').mentions, 2);
    // Same name, same row: no second Maya.
    expect(second.entities, hasLength(1));
    expect(second.entities.keys.single, first.entities.keys.single);
  });

  test('supersede stamps relation and re-assertion clears it', () {
    final withRelation = merge(
      JournalState.empty(),
      'Maya works on Atlas.',
      const GraphPatch(
        entities: [
          EntityPatch(name: 'Maya', type: EntityType.person),
          EntityPatch(name: 'Atlas', type: EntityType.project),
        ],
        relations: [
          RelationPatch(
            source: 'Maya',
            target: 'Atlas',
            label: 'works_on',
          ),
        ],
        supersedes: [],
      ),
    ).next;
    final relationId = relationBetween(withRelation, 'Maya', 'Atlas').id;

    final superseded = merge(
      withRelation,
      'Maya is not on Atlas.',
      GraphPatch(
        entities: const [],
        relations: const [],
        supersedes: [relationId],
      ),
    ).next;

    expect(superseded.relations[relationId]?.supersededAt, isNotNull);

    final healed = merge(
      superseded,
      'Actually Maya works on Atlas.',
      const GraphPatch(
        entities: [
          EntityPatch(name: 'Maya', type: EntityType.person),
          EntityPatch(name: 'Atlas', type: EntityType.project),
        ],
        relations: [
          RelationPatch(
            source: 'Maya',
            target: 'Atlas',
            label: 'works_on',
          ),
        ],
        supersedes: [],
      ),
    ).next;

    expect(healed.relations[relationId]?.supersededAt, isNull);
  });

  test('questions dedupe newest-first and cap at eight', () {
    var state = merge(
      JournalState.empty(),
      'Project Atlas came up.',
      const GraphPatch(
        entities: [
          EntityPatch(
            name: 'Project Atlas',
            type: EntityType.project,
            questions: ['What is Atlas?', 'Who is on it?'],
          ),
        ],
        relations: [],
        supersedes: [],
      ),
    ).next;

    state = merge(
      state,
      'More about Project Atlas.',
      const GraphPatch(
        entities: [
          EntityPatch(
            name: 'Project Atlas',
            type: EntityType.project,
            questions: [
              'Who is on it?',
              'What problem does it solve?',
              'What is the deadline?',
              'What changed recently?',
              'What is risky?',
              'Who owns it?',
              'What is done?',
              'What is next?',
              'What is extra?',
            ],
          ),
        ],
        relations: [],
        supersedes: [],
      ),
    ).next;

    final questions = named(state, 'Project Atlas').questions;
    expect(questions, hasLength(8));
    expect(questions?.first, 'Who is on it?');
    expect(questions, contains('What problem does it solve?'));
    expect(questions?.where((q) => q == 'Who is on it?'), hasLength(1));
  });

  test('relation backfill bumps endpoint mention counts from prior state', () {
    final now = DateTime.utc(2026, 6, 13);
    final state = JournalState(
      entries: [
        JournalEntry(
          id: 'entry-1',
          text: 'Maya and Atlas existed already.',
          createdAt: now,
          entityIds: const ['maya', 'atlas'],
          relationIds: const [],
        ),
      ],
      entities: {
        'maya': Entity(
          id: 'maya',
          name: 'Maya',
          type: EntityType.person,
          metadata: const {},
          mentions: 1,
          firstSeen: now,
          lastSeen: now,
        ),
        'atlas': Entity(
          id: 'atlas',
          name: 'Atlas',
          type: EntityType.project,
          metadata: const {},
          mentions: 1,
          firstSeen: now,
          lastSeen: now,
        ),
      },
      relations: const {},
      followUps: const [],
    );

    final next = merge(
      state,
      'Maya works on Atlas.',
      const GraphPatch(
        entities: [],
        relations: [
          RelationPatch(source: 'Maya', target: 'Atlas', label: 'works_on'),
        ],
        supersedes: [],
      ),
    ).next;

    expect(named(next, 'Maya').mentions, 2);
    expect(named(next, 'Atlas').mentions, 2);
  });

  test('change carries the full touched entities/relations for a fresh turn',
      () {
    final result = merge(
      JournalState.empty(),
      'Maya works on Atlas.',
      const GraphPatch(
        entities: [
          EntityPatch(name: 'Maya', type: EntityType.person),
          EntityPatch(name: 'Atlas', type: EntityType.project),
        ],
        relations: [
          RelationPatch(source: 'Maya', target: 'Atlas', label: 'works_on'),
        ],
        supersedes: [],
      ),
    );

    expect(result.change.entryText, 'Maya works on Atlas.');
    final maya = named(result.next, 'Maya').id;
    final atlas = named(result.next, 'Atlas').id;
    expect(result.change.entryEntityIds, unorderedEquals([maya, atlas]));
    final rel = result.change.relations.single;
    expect(result.change.entryRelationIds, [rel.id]);
    expect(
      result.change.entities.map((e) => e.id),
      unorderedEquals([maya, atlas]),
    );
    expect(rel.source, maya);
    expect(rel.target, atlas);
    // Random ids: nothing in them spells a name (LM-94).
    for (final id in [maya, atlas, rel.id, result.entryId]) {
      expect(id, matches(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$')));
    }
    expect(result.change.followUp, isNull);
    expect(result.change.askedQuestion, isNull);
  });

  test(
      'change.relations includes a relation touched ONLY via supersedes '
      '(not referenced by entry.relationIds)', () {
    final withRelation = merge(
      JournalState.empty(),
      'Maya works on Atlas.',
      const GraphPatch(
        entities: [
          EntityPatch(name: 'Maya', type: EntityType.person),
          EntityPatch(name: 'Atlas', type: EntityType.project),
        ],
        relations: [
          RelationPatch(source: 'Maya', target: 'Atlas', label: 'works_on'),
        ],
        supersedes: [],
      ),
    ).next;
    final relationId = relationBetween(withRelation, 'Maya', 'Atlas').id;

    final result = merge(
      withRelation,
      'Maya is not on Atlas.',
      GraphPatch(
        entities: const [],
        relations: const [],
        supersedes: [relationId],
      ),
    );

    // The turn itself named no entities/relations directly...
    expect(result.change.entryEntityIds, isEmpty);
    expect(result.change.entryRelationIds, isEmpty);
    // ...but the superseded relation must still be in the upsert list, with
    // its supersededAt set, or commit_notebook would never persist the
    // supersede at all.
    expect(result.change.relations, hasLength(1));
    expect(result.change.relations.single.id, relationId);
    expect(result.change.relations.single.supersededAt, isNotNull);
  });
}
