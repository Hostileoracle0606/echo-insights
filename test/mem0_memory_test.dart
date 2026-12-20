import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lumen/logic/context_materialiser.dart';
import 'package:lumen/services/mem0_memory_service.dart';
import 'package:lumen/services/retrieve_memory_service.dart';

void main() {
  Mem0MemoryService service(MockClient c,
          {Future<String?> Function()? token,
          Duration timeout = const Duration(seconds: 1)}) =>
      Mem0MemoryService(
        baseUrl: 'https://rt.example/',
        accessTokenProvider: token ?? () async => 'tok',
        client: c,
        timeout: timeout,
      );

  group('Mem0MemoryService', () {
    test('posts the query with the bearer token and returns the context',
        () async {
      late http.Request seen;
      final s = service(MockClient((r) async {
        seen = r;
        return http.Response(
            jsonEncode(
                {'context': '## Memory\n- a (said 2026-01-02)', 'quotes': []}),
            200);
      }));
      expect(await s.search('how many coins'), contains('## Memory'));
      expect(seen.url.toString(), 'https://rt.example/v1/memory/search');
      expect(seen.headers['authorization'], 'Bearer tok');
      expect(jsonDecode(seen.body), {'query': 'how many coins'});
    });

    test('exportAll fetches the caller\'s memories with a GET and restores names',
        () async {
      final service = Mem0MemoryService(
        baseUrl: 'https://rt.example',
        accessTokenProvider: () async => 'tok',
        client: MockClient((r) async {
          expect(r.method, 'GET');
          expect(r.url.toString(), 'https://rt.example/v1/memory/export');
          expect(r.headers['authorization'], 'Bearer tok');
          return http.Response(
              jsonEncode({
                'memories': [
                  {'id': 'm1', 'memory': 'User met P1', 'metadata': {'date': 'd'}}
                ]
              }),
              200);
        }),
      );
      final out = await service.exportAll(
          rehydrate: (t) async => t.replaceAll('P1', 'Ava'));
      expect(out, [
        {'id': 'm1', 'memory': 'User met Ava', 'metadata': {'date': 'd'}}
      ]);
    });

    test('exportAll throws on a failure (the export then says so)', () async {
      final service = Mem0MemoryService(
        baseUrl: 'https://rt.example',
        accessTokenProvider: () async => 'tok',
        client: MockClient((r) async => http.Response('no', 503)),
      );
      expect(service.exportAll(), throwsA(isA<StateError>()));
    });

    test('failures come back empty', () async {
      expect(
          await service(MockClient((_) async => http.Response('no', 500)))
              .search('coins?'),
          '');
      expect(
          await service(MockClient((_) async => throw Exception('down')))
              .search('coins?'),
          '');
      expect(
          await service(MockClient((_) async => http.Response('[]', 200)))
              .search('coins?'),
          '');
      expect(
          await service(MockClient((_) async => http.Response('{}', 200)),
              token: () async => null).search('coins?'),
          '');
    });

    test('a slow answer times out to empty', () async {
      final s = service(
          MockClient((_) => Future.delayed(const Duration(milliseconds: 300),
              () => http.Response('{"context":"x"}', 200))),
          timeout: const Duration(milliseconds: 20));
      expect(await s.search('coins?'), '');
    });
  });

  group('recallMemory', () {
    const facts = '## Facts\n- coins: 37';
    const retrieval = MemoryRetrieval(
      context: '## People\n- Sam\n$facts\n## Other\n- x',
      entityIds: ['coins'],
      quotes: [],
    );
    Future<MemoryRetrieval> retrieve() async => retrieval;
    Future<String> up(String t) async => t.toUpperCase();

    test('flag off is exactly retrieve-memory and never touches Mem0',
        () async {
      var called = false;
      final r = await recallMemory(
        query: 'q',
        retrieve: retrieve,
        searchMem0: (_) async {
          called = true;
          return 'm';
        },
        enabled: false,
      );
      expect(identical(r, retrieval), isTrue);
      expect(called, isFalse);
    });

    test('both sides: pseudonymized query, rehydrated memories + facts section',
        () async {
      String? sent;
      final r = await recallMemory(
        query: 'ask',
        retrieve: retrieve,
        searchMem0: (q) async {
          sent = q;
          return '## Memory\n- standin said';
        },
        dehydrate: (t) async => 'pseudo-$t',
        rehydrate: (t) async => t.replaceAll('standin', 'Sam'),
        enabled: true,
      );
      expect(sent, 'pseudo-ask');
      expect(r.context, '## Memory\n- Sam said\n## Facts\n- coins: 37');
      expect(r.entityIds, ['coins']);
      expect(r.quotes, isEmpty);
      expect(memoryToolResult(r)['context'], r.context);
    });

    test('Mem0 failing returns retrieve-memory alone, in full', () async {
      final r = await recallMemory(
          query: 'q',
          retrieve: retrieve,
          searchMem0: (_) async => throw Exception('x'),
          enabled: true);
      expect(identical(r, retrieval), isTrue);
    });

    test('a dehydrate failure sends nothing to Mem0', () async {
      var called = false;
      final r = await recallMemory(
          query: 'q',
          retrieve: retrieve,
          searchMem0: (_) async {
            called = true;
            return 'm';
          },
          dehydrate: (_) async => throw StateError('swap'),
          enabled: true);
      expect(called, isFalse);
      expect(identical(r, retrieval), isTrue);
    });

    test('retrieve-memory empty returns Mem0 alone', () async {
      final r = await recallMemory(
          query: 'q',
          retrieve: () async => MemoryRetrieval.empty,
          searchMem0: (_) async => '## Memory\n- a',
          rehydrate: up,
          enabled: true);
      expect(r.context, '## MEMORY\n- A');
      expect(r.quotes, isEmpty);
    });

    test('keeps retrieve-memory quotes', () async {
      final withQuote = MemoryRetrieval.fromData({
        'version': 2,
        'context': facts,
        'entityIds': <String>[],
        'quotes': [
          {
            'entryId': 'e',
            'notebookId': 'n',
            'notebookTitle': '',
            'turnId': null,
            'spokenAt': null,
            'createdAt': '2026-10-22T09:00:00Z',
            'text': 'I bought one more.',
          }
        ],
      });
      final r = await recallMemory(
          query: 'q',
          retrieve: () async => withQuote,
          searchMem0: (_) async => 'M',
          enabled: true);
      expect(r.quotes.single.text, 'I bought one more.');
      expect(r.context, 'M\n$facts');
    });
  });

  group('Mem0 under the phone\'s rules (PR #61/#62)', () {
    const retrieval = MemoryRetrieval(
        context: '## Facts\n- coins: 37', entityIds: [], quotes: []);

    test('forgotten names are redacted and removed people dropped, after '
        'names are restored', () async {
      final r = await recallMemory(
        query: 'q',
        retrieve: () async => retrieval,
        searchMem0: (_) async =>
            '## Memory\n- P1 went hiking (said 2023-11-30)\n'
            '- User called P2 about the shed (said 2023-12-01)\n'
            '- User bought coins (said 2023-12-02)',
        rehydrate: (t) async => t
            .replaceAll('P1', 'Dana Whitfield')
            .replaceAll('P2', 'Allotment Shed'),
        redact: (t) => t.replaceAll('Dana Whitfield', 'someone'),
        blocked: () => {'allotment-shed'},
        enabled: true,
      );
      expect(
          r.context,
          '## Memory\n- someone went hiking (said 2023-11-30)\n'
          '- User bought coins (said 2023-12-02)\n## Facts\n- coins: 37');
    });

    test('nothing left after the rules leaves Mem0 out', () async {
      final r = await recallMemory(
        query: 'q',
        retrieve: () async => retrieval,
        searchMem0: (_) async => '## Memory\n- Dana went out (said 2023-11-30)',
        blocked: () => {'dana'},
        enabled: true,
      );
      expect(identical(r, retrieval), isTrue);
    });

    test('mentionsAnySlug matches a run of words, not a part of one', () {
      expect(mentionsAnySlug('met Dana Whitfield today', {'dana-whitfield'}),
          isTrue);
      expect(mentionsAnySlug('Dana went out', {'dana'}), isTrue);
      expect(mentionsAnySlug('Danaë went out', {'dana'}), isFalse);
      expect(mentionsAnySlug('nothing here', const {}), isFalse);
    });
  });

  group('Mem0 time budget and circuit breaker', () {
    const retrieval = MemoryRetrieval(
        context: '## Facts\n- coins: 37', entityIds: [], quotes: []);
    const budget = Duration(milliseconds: 50);

    test('a slow name swap counts inside the budget: Mem0 is dropped in time',
        () async {
      for (final slow in ['dehydrate', 'rehydrate']) {
        final clock = Stopwatch()..start();
        final r = await recallMemory(
          query: 'q',
          retrieve: () async => retrieval,
          searchMem0: (_) async => '## Memory\n- a',
          dehydrate: (t) async {
            if (slow == 'dehydrate') await Future<void>.delayed(const Duration(seconds: 5));
            return t;
          },
          rehydrate: (t) async {
            if (slow == 'rehydrate') await Future<void>.delayed(const Duration(seconds: 5));
            return t;
          },
          timeout: budget,
          enabled: true,
        );
        expect(identical(r, retrieval), isTrue, reason: slow);
        expect(clock.elapsed, lessThan(const Duration(seconds: 2)), reason: slow);
      }
    });

    test('after 2 timeouts Mem0 is skipped for 60 s, then tried again',
        () async {
      var now = DateTime.utc(2026, 12, 20, 9);
      final breaker = Mem0CircuitBreaker(clock: () => now);
      var calls = 0;
      var slow = true;
      Future<MemoryRetrieval> ask() => recallMemory(
            query: 'q',
            retrieve: () async => retrieval,
            searchMem0: (_) async {
              calls++;
              if (slow) await Future<void>.delayed(const Duration(seconds: 5));
              return '## Memory\n- a';
            },
            timeout: budget,
            breaker: breaker,
            enabled: true,
          );
      await ask();
      await ask();
      expect(calls, 2);
      expect(breaker.allows, isFalse);
      final skipped = await ask();
      expect(calls, 2, reason: 'open: Mem0 is not called');
      expect(identical(skipped, retrieval), isTrue);

      now = now.add(const Duration(seconds: 61));
      slow = false;
      final back = await ask();
      expect(calls, 3);
      expect(back.context, startsWith('## Memory'));
      expect(breaker.allows, isTrue);
    });

    test('one timeout then a success does not open it', () async {
      final breaker = Mem0CircuitBreaker();
      breaker.recordTimeout();
      breaker.recordSuccess();
      breaker.recordTimeout();
      expect(breaker.allows, isTrue);
    });
  });

  group('increment facts', () {
    test('an increment renders as a change, not a total', () {
      final f = WorkingFact.tryFromJson({
        'entityId': 'coins',
        'attribute': 'count',
        'valueNum': 3,
        'unit': 'coins',
        'status': 'confirmed',
        'change': 'increment',
      })!;
      expect(f.change, 'increment');
      expect(f.render(), 'count: +3 coins (a change, no total said)');
    });

    test('a negative increment and a missing change field', () {
      final neg = WorkingFact.tryFromJson({
        'entityId': 'c',
        'attribute': 'count',
        'valueNum': -2,
        'status': 'confirmed',
        'change': 'increment',
      })!;
      expect(neg.render(), 'count: -2 (a change, no total said)');
      final total = WorkingFact.tryFromJson({
        'entityId': 'c',
        'attribute': 'count',
        'valueNum': 37,
        'status': 'confirmed',
      })!;
      expect(total.change, 'set');
      expect(total.render(), 'count: 37');
    });
  });
}
