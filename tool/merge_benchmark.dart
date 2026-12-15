// LM-94 step 1: how long does the Dart graph merge take for a big notebook?
//
// Synthetic data only: counts, invented names. Nothing here reads a database
// or a real notebook. Run on the host with:
//
//   flutter test tool/merge_benchmark.dart --plain-name merge_benchmark
//
// It is a `flutter test` file (not `dart run`) because the merge imports
// Flutter packages. It runs in the JIT, on this machine: NOT an iPhone number.
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/logic/merge.dart';
import 'package:lumen/models/entity.dart';
import 'package:lumen/models/graph_patch.dart';
import 'package:lumen/models/journal_state.dart';

/// One notebook of [entities] entities and [relations] relations, built by
/// merging patches of 5 entities and 6 relations each, as extraction would.
JournalState buildNotebook(int entities, int relations) {
  var state = JournalState.empty();
  final names = [for (var i = 0; i < entities; i++) 'Entity Number $i'];
  var made = 0;
  var rels = 0;
  while (made < entities || rels < relations) {
    final ents = <EntityPatch>[];
    for (var k = 0; k < 5 && made < entities; k++, made++) {
      ents.add(EntityPatch(
        name: names[made],
        type: EntityType.values[made % EntityType.values.length],
        description: 'A synthetic description number $made of moderate length.',
        questions: ['What happened with entity $made?'],
      ));
    }
    final rs = <RelationPatch>[];
    for (var k = 0; k < 6 && rels < relations; k++, rels++) {
      final a = names[rels % max(made, 1)];
      final b = names[(rels * 7 + 1) % max(made, 1)];
      if (a == b) continue;
      rs.add(RelationPatch(source: a, target: b, label: 'rel_${rels % 12}'));
    }
    state = merge(
            state,
            'Synthetic turn text.',
            GraphPatch(entities: ents, relations: rs, supersedes: const []))
        .next;
  }
  return state;
}

void main() {
  test('merge_benchmark', () {
    for (final shape in const [(200, 300), (2000, 3000)]) {
      final state = buildNotebook(shape.$1, shape.$2);
      // The turn to merge: 8 entities (4 known, 4 new), 8 relations.
      final names = state.entities.values.map((e) => e.name).toList();
      final patch = GraphPatch(
        entities: [
          for (var i = 0; i < 4; i++)
            EntityPatch(name: names[i * 3], type: EntityType.person),
          for (var i = 0; i < 4; i++)
            EntityPatch(name: 'Fresh Name $i', type: EntityType.place),
        ],
        relations: [
          for (var i = 0; i < 8; i++)
            RelationPatch(
                source: names[i], target: 'Fresh Name ${i % 4}', label: 'met'),
        ],
        supersedes: const [],
      );
      for (var i = 0; i < 20; i++) {
        merge(state, 'warm up', patch); // JIT warm-up, not timed
      }
      final runs = <int>[];
      for (var i = 0; i < 25; i++) {
        final clock = Stopwatch()..start();
        merge(state, 'A turn of synthetic text.', patch);
        runs.add(clock.elapsedMicroseconds);
      }
      runs.sort();
      // ignore: avoid_print
      print('merge_benchmark: ${shape.$1} entities, ${shape.$2} relations: '
          'median ${runs[runs.length ~/ 2]} us, min ${runs.first} us, '
          'max ${runs.last} us (25 runs)');
    }
  });
}
