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
import 'package:lumen/services/pseudonym_worker.dart';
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

// merge() calls here use readableIds: true, as prepareTurnCommit does in
// production (#62): earlier-session ids are the server's readable slugs.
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
        readableIds: true,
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
        readableIds: true,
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
        readableIds: true,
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
        readableIds: true,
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

  group('extraction context matching', () {
    Entity named(String id, String name, {String? description}) => Entity(
          id: id,
          name: name,
          type: EntityType.person,
          description: description,
          metadata: const {},
          mentions: 1,
          firstSeen: DateTime.utc(2026),
          lastSeen: DateTime.utc(2026),
        );
    JournalState holding(List<Entity> list) => JournalState.empty()
        .copyWith(entities: {for (final e in list) e.id: e});
    List<String> ids(String transcript, List<Entity> list,
            {List<String> retrieved = const [], int budget = 1800}) =>
        compileExtractionContext(
          transcript: transcript,
          state: holding(list),
          retrievedEntityIds: retrieved,
          recentTurns: const [],
          budget: budget,
        ).entities.map((e) => e.id).toList();

    test('a name inside a longer word is not a match', () {
      expect(ids('Alan came by.', [named('al', 'Al'), named('sam', 'Sam')]),
          isEmpty);
      expect(ids('Samantha came by.', [named('sam', 'Sam')]), isEmpty);
      expect(ids('Sam came by, and so did Maya Ortiz.',
              [named('sam', 'Sam'), named('maya-ortiz', 'Maya Ortiz')]),
          ['sam', 'maya-ortiz']);
    });

    test('a one-word name needs three characters', () {
      expect(ids('Al came by.', [named('al', 'Al')]), isEmpty);
      expect(ids('Jo Park came by.', [named('jo-park', 'Jo Park')]),
          ['jo-park']);
    });

    test('punctuation is a word break, and Unicode letters are kept', () {
      expect(ids("Priya's sister called.", [named('priya', 'Priya')]),
          ['priya']);
      expect(ids('Priya\u2019s sister called.', [named('priya', 'Priya')]),
          ['priya']);
      expect(ids('Zo\u00eb called.', [named('zoe', 'Zo\u00eb')]), ['zoe']);
      expect(ids('I saw Jos\u00e9 today.', [named('jose', 'Jos\u00e9')]),
          ['jose']);
      expect(ids('I saw Jos\u00e9 today.', [named('jos', 'Jos')]), isEmpty,
          reason: 'an accent is a letter, not something to delete');
      expect(ids('Mary-Kate came by.', [named('mary-kate', 'Mary-Kate')]),
          ['mary-kate']);
      expect(ids('Mary Kate came by.', [named('mary-kate', 'Mary-Kate')]),
          ['mary-kate']);
      expect(ids('Priya\u2014she called.', [named('priya', 'Priya')]),
          ['priya'],
          reason: 'an em-dash separates words');
    });

    test('the three-character floor counts letters, not bytes', () {
      expect(ids('Zo\u00eb called.', [named('zo', 'Zo')]), isEmpty);
      expect(ids('\u674e\u660e called.', [named('li-ming', '\u674e\u660e')]),
          isEmpty);
      expect(ids('Zo\u00eb called.', [named('zoe', 'Zo\u00eb')]), ['zoe']);
    });

    test('one that does not fit is skipped, not the end of the list', () {
      final big = named('big', 'Big Thing', description: List.filled(400, 'word').join(' '));
      final small = named('small', 'Small Thing');
      final result = ids('Hello there friend.', [big, small],
          retrieved: ['big', 'small'], budget: 120);
      expect(result, ['small']);
    });
  });

  group('merge supersedes a relation from an earlier session', () {
    final austin = EarlierMemory.fromJson({
      'entities': [
        {'id': 'maya', 'name': 'Maya', 'type': 'person'},
        {
          'id': 'austin',
          'name': 'Austin',
          'type': 'place',
          'mentions': 3,
          'firstSeen': '2026-11-02T00:00:00Z',
          'lastSeen': '2026-11-02T00:00:00Z',
        },
      ],
      'relations': [
        {
          'id': 'maya__lives_in__austin',
          'source': 'maya',
          'target': 'austin',
          'label': 'lives_in'
        },
      ],
    });
    final move = GraphPatch.fromJson({
      'entities': [
        {'name': 'Maya', 'type': 'person'},
        {'name': 'Dayton', 'type': 'place'},
      ],
      'relations': [
        {'source': 'Maya', 'target': 'Dayton', 'label': 'lives_in'},
      ],
      'supersedes': ['maya__lives_in__austin'],
    });

    test('the superseded relation and its ends are in the commit', () {
      final result = merge(JournalState.empty(), 'Maya moved to Dayton.', move,
          known: austin.entities, knownRelations: austin.relations,
          readableIds: true);
      final byId = {for (final r in result.change.relations) r.id: r};
      expect(byId['maya__lives_in__austin']!.supersededAt, isNotNull);
      expect(byId['maya__lives_in__dayton']!.supersededAt, isNull);
      final declared = result.change.entities.map((e) => e.id).toSet();
      expect(declared, containsAll(['maya', 'austin', 'dayton']));
      expect(result.change.entryEntityIds, isNot(contains('austin')),
          reason: 'declared for the relation, not mentioned');
      final austinRow =
          result.change.entities.singleWhere((e) => e.id == 'austin');
      expect(austinRow.mentions, 0, reason: 'not counted as a mention');
      expect(austinRow.lastSeen, DateTime.utc(2026, 11, 2),
          reason: 'its earlier last-seen is kept');
    });

    test('only Dayton is active across notebooks (user_relations rule)', () {
      final monday = DateTime.utc(2026, 11, 2);
      // Monday's notebook: the earlier row, unsuperseded.
      final rows = <({String id, DateTime created, DateTime? superseded})>[
        (id: 'maya__lives_in__austin', created: monday, superseded: null),
      ];
      final result = merge(JournalState.empty(), 'Maya moved to Dayton.', move,
          known: austin.entities, knownRelations: austin.relations,
          readableIds: true);
      for (final r in result.change.relations) {
        rows.add((id: r.id, created: r.createdAt, superseded: r.supersededAt));
      }
      // active: latest unsuperseded created_at > latest superseded_at.
      bool active(String id) {
        final mine = rows.where((r) => r.id == id);
        final live = mine.where((r) => r.superseded == null).map((r) => r.created);
        final dead = mine.where((r) => r.superseded != null).map((r) => r.superseded!);
        if (live.isEmpty) return false;
        final latestLive = live.reduce((a, b) => a.isAfter(b) ? a : b);
        return dead.isEmpty ||
            latestLive.isAfter(dead.reduce((a, b) => a.isAfter(b) ? a : b));
      }

      expect(active('maya__lives_in__austin'), isFalse);
      expect(active('maya__lives_in__dayton'), isTrue);
    });

    test('without the known relation the supersede is dropped, as before', () {
      final result = merge(JournalState.empty(), 'Maya moved to Dayton.', move,
          known: austin.entities,
          readableIds: true);
      expect(result.change.relations.map((r) => r.id),
          ['maya__lives_in__dayton']);
    });

    test('a relation to someone the user removed is not declared', () {
      final result = merge(JournalState.empty(), 'Maya moved to Dayton.', move,
          suppressed: {'austin'},
          known: austin.entities,
          knownRelations: austin.relations,
          readableIds: true);
      expect(result.change.relations.map((r) => r.id),
          ['maya__lives_in__dayton']);
    });
  });

  group('EarlierMemoryCache', () {
    test('keeps only a success; a failure is retried after the back-off',
        () async {
      var clock = DateTime.utc(2026, 12, 1);
      var calls = 0;
      var fail = true;
      final cache = EarlierMemoryCache(() async {
        calls++;
        return fail ? null : earlier;
      }, now: () => clock, retryAfter: const Duration(seconds: 15));

      expect(await cache.start('nb'), isNull);
      expect(calls, 1);
      clock = clock.add(const Duration(seconds: 5));
      expect(await cache.start('nb'), isNull);
      expect(calls, 1, reason: 'still backing off');
      clock = clock.add(const Duration(seconds: 11));
      fail = false;
      expect(await cache.start('nb'), isNotNull);
      expect(calls, 2);
      expect(await cache.start('nb'), isNotNull);
      expect(calls, 2, reason: 'a success is kept for the session');
    });

    test('a load that lands after the notebook changed is not assigned',
        () async {
      final late = Completer<EarlierMemory?>();
      final cache = EarlierMemoryCache(() => late.future);
      final first = cache.start('nb-1');
      final second = cache.start('nb-2');
      late.complete(earlier);
      expect(await first, isNull);
      expect(cache.peek('nb-1'), isNull);
      expect(cache.peek('nb-2'), isNull);
      await second;
    });

    test('a load that lands after clear() syncs nothing and keeps nothing',
        () async {
      final late = Completer<EarlierMemory?>();
      final synced = <String>[];
      final cache = EarlierMemoryCache(
        () => late.future,
        sync: (entities) async => synced.addAll(entities.map((e) => e.id)),
      );
      final pending = cache.start('nb');
      cache.clear();
      late.complete(earlier);
      expect(await pending, isNull);
      expect(synced, isEmpty);
      expect(cache.peek('nb'), isNull);
    });

    test('after clear() the next start loads again', () async {
      var calls = 0;
      final late = Completer<EarlierMemory?>();
      final cache = EarlierMemoryCache(() {
        calls++;
        return calls == 1 ? late.future : Future.value(earlier);
      });
      unawaited(cache.start('nb'));
      cache.clear();
      expect(await cache.start('nb'), isNotNull);
      expect(calls, 2);
      late.complete(null);
    });

    test('the name map is synced once, in the load, without blocked ids',
        () async {
      final synced = <String>[];
      final cache = EarlierMemoryCache(
        () async => earlier,
        sync: (entities) async => synced.addAll(entities.map((e) => e.id)),
      );
      await cache.start('nb', blocked: () => {'saint-corin'});
      await cache.start('nb');
      expect(synced, ['felix-navarro']);
    });

    test('a failed sync is a failed load', () async {
      var clock = DateTime.utc(2026, 12, 1);
      var calls = 0;
      final cache = EarlierMemoryCache(
        () async => earlier,
        sync: (_) async {
          calls++;
          throw StateError('map');
        },
        now: () => clock,
      );
      expect(await cache.start('nb'), isNull);
      expect(cache.peek('nb'), isNull);
      expect(await cache.start('nb'), isNull);
      expect(calls, 1, reason: 'backing off');
    });

    test('one deadline covers the load and the sync; a timeout backs off',
        () async {
      var clock = DateTime.utc(2026, 12, 1);
      var loads = 0;
      final hang = Completer<void>();
      final cache = EarlierMemoryCache(
        () async {
          loads++;
          return earlier;
        },
        sync: (_) => hang.future,
        loadTimeout: const Duration(milliseconds: 30),
        now: () => clock,
        retryAfter: const Duration(seconds: 15),
      );
      expect(await cache.start('nb'), isNull);
      expect(cache.peek('nb'), isNull);
      expect(await cache.start('nb'), isNull);
      expect(loads, 1, reason: 'the timeout is a failure: back off');
      clock = clock.add(const Duration(seconds: 16));
      await cache.start('nb');
      expect(loads, 2);
    });

    test('a turn waits for a load in flight once, then uses what has landed',
        () async {
      final hang = Completer<EarlierMemory?>();
      final cache = EarlierMemoryCache(() => hang.future);
      const wait = Duration(milliseconds: 150);
      final first = Stopwatch()..start();
      expect(await cache.forTurn('nb', wait: wait), isNull);
      expect(first.elapsedMilliseconds, greaterThanOrEqualTo(120));
      final second = Stopwatch()..start();
      expect(await cache.forTurn('nb', wait: wait), isNull);
      expect(second.elapsedMilliseconds, lessThan(60));
      hang.complete(earlier);
      await Future<void>.delayed(Duration.zero);
      expect((await cache.forTurn('nb', wait: wait))!.entities,
          contains('felix-navarro'));
    });

    test('anyone blocked when it lands is left out; clear and drop work',
        () async {
      final cache = EarlierMemoryCache(() async => earlier);
      final held = await cache.start('nb', blocked: () => {'saint-corin'});
      expect(held!.entities.keys, ['felix-navarro']);
      cache.drop({'felix-navarro'});
      expect(cache.peek('nb')!.entities, isEmpty);
      cache.clear();
      expect(cache.peek('nb'), isNull);
    });
  });

  group('name map sync', () {
    test('earlier-session entities are not synced again each turn', () async {
      final host = _CountingHost();
      final service = ExtractGraphService(
        baseUrl: 'https://runtime.example.com',
        accessTokenProvider: () async => 'token',
        pseudonyms: testPseudonyms(host: host),
        client: MockClient((_) async => http.Response(
            jsonEncode({
              'patch': {
                'entities': <Object>[],
                'relations': <Object>[],
                'supersedes': <Object>[],
              },
            }),
            200)),
      );
      final state = withEarlierSessions(JournalState.empty(), earlier);
      Future<void> turn(String id, {Set<String> ids = const {}}) =>
          service.extract(
            notebookId: '8e03b8f4-4f20-4df3-8398-d854adc32b14',
            turnId: id,
            extractorVersion: 'v',
            text: 'Felix Navarro invited me to dinner.',
            state: state,
            mode: 'granular',
            maxRetries: 0,
            earlierSessionIds: ids,
          );
      await turn('t1', ids: {'felix-navarro', 'saint-corin'});
      expect(host.syncedNames, isNot(contains('Felix Navarro')),
          reason: 'they were synced when loaded, not per turn');
      await turn('t2');
      expect(host.syncedNames, contains('Felix Navarro'),
          reason: 'without the marker they are an ordinary graph');
    });
  });
}

class _CountingHost implements PseudonymHost {
  final _inner = InlinePseudonymHost();
  final syncedNames = <String>[];

  @override
  Future<R> run<R>(PseudonymJob<R> job) {
    if (job.runtimeType.toString() == '_SyncEntitiesJob') {
      syncedNames.addAll([
        for (final e in (job as dynamic).entities as List) (e as Entity).name,
      ]);
    }
    return _inner.run(job);
  }
}
