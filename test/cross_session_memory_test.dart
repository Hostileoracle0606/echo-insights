// LM-130: extraction sees the user's memory from earlier sessions.
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lumen/logic/cross_session_memory.dart';
import 'package:lumen/logic/forget_redaction.dart';
import 'package:lumen/logic/merge.dart';
import 'package:lumen/models/entity.dart';
import 'package:lumen/models/graph_patch.dart';
import 'package:lumen/models/journal_state.dart';
import 'package:lumen/services/extract_graph_service.dart';
import 'package:lumen/services/extraction_context.dart';
import 'package:lumen/services/user_graph_service.dart';

import 'support/pseudonyms.dart';

final _userGraph = {
  'entityCount': 2,
  'relationCount': 1,
  'entities': [
    {
      'id': 'felix-navarro',
      'name': 'Felix Navarro',
      'type': 'person',
      'description': 'Physical therapist at Saint Corin',
      'mentions': 2,
      'firstSeen': '2026-11-01T10:00:00Z',
      'lastSeen': '2026-11-01T10:00:00Z',
      'notebookCount': 1,
    },
    {
      'id': 'saint-corin',
      'name': 'Saint Corin',
      'type': 'organization',
      'description': null,
      'mentions': 1,
      'firstSeen': '2026-11-01T10:00:00Z',
      'lastSeen': '2026-11-01T10:00:00Z',
      'notebookCount': 1,
    },
  ],
  'relations': [
    {
      'id': 'felix-navarro__works_at__saint-corin',
      'source': 'felix-navarro',
      'target': 'saint-corin',
      'label': 'works_at',
    },
  ],
};

void main() {
  final earlier = EarlierMemory.fromJson(_userGraph);

  group('EarlierMemory / withEarlierSessions', () {
    test('reads the get_user_graph answer and skips what is malformed', () {
      final memory = EarlierMemory.fromJson({
        'entities': [
          ..._userGraph['entities'] as List,
          {'id': '', 'name': 'x'},
          'junk',
          {'id': 'odd', 'name': 'Odd', 'type': 'not-a-type'},
        ],
        'relations': [
          {'id': 'r'},
        ],
      });
      expect(memory.entities.keys, ['felix-navarro', 'saint-corin', 'odd']);
      expect(memory.entities['felix-navarro']!.type, EntityType.person);
      expect(memory.entities['odd']!.type, EntityType.other);
      expect(memory.relations, isEmpty);
      expect(EarlierMemory.fromJson(null).entities, isEmpty);
    });

    test('the notebook\'s own record wins; blocked ids never come in', () {
      final mine = Entity(
        id: 'felix-navarro',
        name: 'Felix Navarro',
        type: EntityType.person,
        description: 'Today',
        metadata: const {},
        mentions: 1,
        firstSeen: DateTime.utc(2026),
        lastSeen: DateTime.utc(2026),
      );
      final view = withEarlierSessions(
        JournalState.empty().copyWith(entities: {'felix-navarro': mine}),
        earlier,
        blocked: {'saint-corin'},
      );
      expect(view.entities['felix-navarro']!.description, 'Today');
      expect(view.entities.keys, ['felix-navarro']);
      expect(view.relations, isEmpty,
          reason: 'a relation with an end that is not in the view is left out');
    });

    test('compileExtractionContext lists an earlier-session person the user names',
        () {
      final context = compileExtractionContext(
        transcript: 'Felix Navarro invited me to dinner.',
        state: withEarlierSessions(JournalState.empty(), earlier),
        retrievedEntityIds: const [],
        recentTurns: const [],
      );
      expect(context.entities.map((e) => e.name), contains('Felix Navarro'));
    });

    test('a first-name mention gets him through retrieval', () {
      final context = compileExtractionContext(
        transcript: 'Felix invited me to dinner.',
        state: withEarlierSessions(JournalState.empty(), earlier),
        retrievedEntityIds: const ['felix-navarro'],
        recentTurns: const [],
      );
      expect(context.entities.map((e) => e.id), ['felix-navarro']);
    });
  });

  group('merge with known earlier-session entities', () {
    test('declares a reused endpoint with its known type, not other', () {
      final result = merge(
        JournalState.empty(),
        'Felix invited me to dinner.',
        const GraphPatch(
          entities: [EntityPatch(name: 'birthday dinner', type: EntityType.event)],
          relations: [
            RelationPatch(
                source: 'Felix Navarro',
                target: 'birthday dinner',
                label: 'invited_to'),
          ],
          supersedes: [],
        ),
        known: earlier.entities,
      );
      final felix =
          result.change.entities.singleWhere((e) => e.id == 'felix-navarro');
      expect(felix.name, 'Felix Navarro');
      expect(felix.type, EntityType.person);
      expect(felix.description, 'Physical therapist at Saint Corin');
    });

    test('an extracted entity reusing an earlier name keeps the known type', () {
      final result = merge(
        JournalState.empty(),
        'Felix is well.',
        const GraphPatch(
          entities: [
            EntityPatch(
                name: 'Felix Navarro',
                type: EntityType.other,
                description: 'Doing well'),
          ],
          relations: [],
          supersedes: [],
        ),
        known: earlier.entities,
      );
      final felix = result.next.entities['felix-navarro']!;
      expect(felix.type, EntityType.person);
      expect(felix.description, 'Doing well');
    });

    test('without known memory an undeclared endpoint is a plain other', () {
      final result = merge(
        JournalState.empty(),
        'x',
        const GraphPatch(entities: [], relations: [
          RelationPatch(
              source: 'Felix Navarro', target: 'dinner', label: 'invited_to'),
        ], supersedes: []),
      );
      expect(result.next.entities['felix-navarro']!.type, EntityType.other);
    });

    test('a suppressed earlier entity is still skipped', () {
      final result = merge(
        JournalState.empty(),
        'Felix Navarro again.',
        const GraphPatch(
            entities: [EntityPatch(name: 'Felix Navarro', type: EntityType.person)],
            relations: [],
            supersedes: []),
        suppressed: {'felix-navarro'},
        known: earlier.entities,
      );
      expect(result.next.entities, isEmpty);
    });
  });

  group('UserGraphService', () {
    test('reads the merged graph', () async {
      final service = UserGraphService.withInvoker(() async => _userGraph);
      final memory = await service.load();
      expect(memory!.entities.keys, contains('felix-navarro'));
    });

    test('fails open: an error or a timeout is null', () async {
      expect(
          await UserGraphService.withInvoker(() async => throw StateError('rls'))
              .load(),
          isNull);
      expect(
          await UserGraphService.withInvoker(
            () => Completer<dynamic>().future,
            timeout: const Duration(milliseconds: 10),
          ).load(),
          isNull);
    });
  });

  group('ExtractGraphService with earlier-session state', () {
    Future<Map<String, dynamic>> bodyFor(
      JournalState state, {
      ForgetRedactor? forgotten,
    }) async {
      late http.Request captured;
      final service = ExtractGraphService(
        baseUrl: 'https://runtime.example.com',
        accessTokenProvider: () async => 'token',
        pseudonyms: testPseudonyms(),
        forgotten: forgotten,
        client: MockClient((request) async {
          captured = request;
          return http.Response(
              jsonEncode({
                'patch': {
                  'entities': <Object>[],
                  'relations': <Object>[],
                  'supersedes': <Object>[],
                },
              }),
              200);
        }),
      );
      await service.extract(
        notebookId: '8e03b8f4-4f20-4df3-8398-d854adc32b14',
        turnId: 't1',
        extractorVersion: 'v',
        text: 'Felix Navarro invited me to dinner.',
        state: state,
        mode: 'granular',
        maxRetries: 0,
      );
      return jsonDecode(captured.body) as Map<String, dynamic>;
    }

    test('an earlier-session person goes into the request', () async {
      final body =
          await bodyFor(withEarlierSessions(JournalState.empty(), earlier));
      final context = body['context'] as Map<String, dynamic>;
      expect((context['entities'] as List).single['type'], 'person');
    });

    test('a forgotten earlier-session person is not in the request', () async {
      final store = MemoryStore();
      final forgotten = ForgetRedactor(store: store, ownerId: () => 'user-1');
      await forgotten.ensureLoaded();
      forgotten.add('felix-navarro', ['Felix Navarro']);
      await forgotten.flush();
      final body = await bodyFor(
        withEarlierSessions(JournalState.empty(), earlier),
        forgotten: forgotten,
      );
      expect(jsonEncode(body).toLowerCase(), isNot(contains('navarro')));
      expect((body['context'] as Map)['entities'], isEmpty);
    });
  });
}
