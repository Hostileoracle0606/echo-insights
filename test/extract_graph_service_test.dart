import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lumen/logic/forgotten_text.dart';
import 'package:lumen/logic/turn_state.dart' show Speaker;
import 'package:lumen/models/journal_state.dart';
import 'package:lumen/services/extract_graph_service.dart';

import 'support/pseudonyms.dart';

void main() {
  const notebookId = '8e03b8f4-4f20-4df3-8398-d854adc32b14';
  final conversationFixture = jsonDecode(
    File('contracts/fixtures/extract-graph-v1.conversation.json')
        .readAsStringSync(),
  ) as Map<String, dynamic>;
  final fixtureTurns = (conversationFixture['recentConversation'] as List)
      .cast<Map<String, dynamic>>()
      .map(
        (turn) => (
          role: Speaker.values.byName(turn['role'] as String),
          text: turn['text'] as String,
        ),
      )
      .toList(growable: false);

  test('sends authenticated extraction context to the Notebook Runtime',
      () async {
    late http.Request captured;
    final service = ExtractGraphService(
      baseUrl: 'https://runtime.example.com/',
      accessTokenProvider: () async => 'signed-user-token',
      pseudonyms: testPseudonyms(),
      client: MockClient((request) async {
        captured = request;
        return http.Response(
          jsonEncode({
            'patch': {
              'entities': [
                {'name': 'Maya', 'type': 'person'},
                {'name': 'Lumen', 'type': 'other'},
              ],
              'relations': <dynamic>[],
              'supersedes': <dynamic>[],
            },
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }),
    );

    final patch = await service.extract(
      notebookId: notebookId,
      turnId: 'turn-123',
      extractorVersion: 'gemini/extract_graph/v2',
      text: 'I met Maya for coffee.',
      state: JournalState.empty(),
      mode: 'granular',
      recentConversation: fixtureTurns,
      maxRetries: 0,
    );

    expect(captured.method, 'POST');
    expect(
      captured.url.toString(),
      'https://runtime.example.com/v1/notebooks/$notebookId/extractions',
    );
    expect(captured.headers['authorization'], 'Bearer signed-user-token');
    expect(captured.headers, isNot(contains('x-goog-api-key')));
    final body = jsonDecode(captured.body) as Map<String, dynamic>;
    expect(body['turnId'], 'turn-123');
    // The version carries the swapped text's hash (LM-56).
    expect(body['extractorVersion'],
        startsWith('gemini/extract_graph/v2#ps-'));
    expect(body['text'], 'I met Maya for coffee.');
    expect(body['mode'], 'granular');
    final context = body['context'] as Map<String, dynamic>;
    expect(context['recentConversation'],
        conversationFixture['recentConversation']);
    expect(patch.entities.map((entity) => entity.name), ['Maya']);
  });

  test('sends when the turn was said, and returns its facts', () async {
    late http.Request captured;
    final service = ExtractGraphService(
      baseUrl: 'https://runtime.example.com/',
      accessTokenProvider: () async => 'signed-user-token',
      pseudonyms: testPseudonyms(),
      client: MockClient((request) async {
        captured = request;
        return http.Response(
          jsonEncode({
            'patch': {
              'entities': [
                {'name': 'savings goal', 'type': 'concept'},
              ],
              'relations': <dynamic>[],
              'supersedes': <dynamic>[],
              'facts': [
                {
                  'entity': 'savings goal',
                  'attribute': 'amount',
                  'valueNum': 8000,
                  'unit': 'USD',
                  'status': 'confirmed',
                },
              ],
            },
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }),
    );
    final patch = await service.extract(
      notebookId: notebookId,
      turnId: 'turn-9',
      extractorVersion: 'gemini/extract_graph/v2',
      text: 'My savings goal is 8k now.',
      state: JournalState.empty(),
      mode: 'granular',
      spokenAt: DateTime.utc(2026, 11, 22, 22, 23),
      maxRetries: 0,
    );
    final body = jsonDecode(captured.body) as Map<String, dynamic>;
    expect(body['spokenAt'], '2026-11-22T22:23:00+00:00');
    expect(patch.facts.single.valueNum, 8000);
  });

  test('surfaces a rejected extraction request instead of returning empty',
      () async {
    final service = ExtractGraphService(
      baseUrl: 'https://runtime.example.com',
      accessTokenProvider: () async => 'signed-user-token',
      pseudonyms: testPseudonyms(),
      client: MockClient(
        (request) async => http.Response(
          jsonEncode({'error': 'invalidRequest'}),
          400,
        ),
      ),
    );

    await expectLater(
      service.extract(
        notebookId: notebookId,
        turnId: 'turn-123',
        extractorVersion: 'gemini/extract_graph/v2',
        text: 'I met Maya for coffee.',
        state: JournalState.empty(),
        mode: 'granular',
        recentConversation: fixtureTurns,
        maxRetries: 0,
      ),
      throwsA(
        isA<GraphExtractionException>()
            .having((error) => error.statusCode, 'statusCode', 400),
      ),
    );
  });

  test('a refused reuse of the turn id carries the runtime code', () async {
    final service = ExtractGraphService(
      baseUrl: 'https://runtime.example.com',
      accessTokenProvider: () async => 'signed-user-token',
      pseudonyms: testPseudonyms(),
      client: MockClient((request) async => http.Response(
            jsonEncode({'status': 'rejected', 'code': 'requestIdReused'}),
            409,
          )),
    );

    await expectLater(
      service.extract(
        notebookId: notebookId,
        turnId: 'turn-123',
        extractorVersion: 'gemini/extract_graph/v2',
        text: 'I met Maya for coffee.',
        state: JournalState.empty(),
        mode: 'granular',
        maxRetries: 0,
      ),
      throwsA(isA<GraphExtractionException>()
          .having((error) => error.statusCode, 'statusCode', 409)
          .having((error) => error.code, 'code', 'requestIdReused')),
    );
  });

  test(
      'waits for an in-progress canonical extraction without spending the error retry budget',
      () async {
    var calls = 0;
    final service = ExtractGraphService(
      baseUrl: 'https://runtime.example.com',
      accessTokenProvider: () async => 'signed-user-token',
      pseudonyms: testPseudonyms(),
      client: MockClient((request) async {
        calls += 1;
        if (calls == 1) {
          return http.Response(
            jsonEncode({
              'status': 'rejected',
              'code': 'inProgress',
              'retryAfterMs': 0,
            }),
            409,
          );
        }
        return http.Response(
          jsonEncode({
            'patch': {
              'entities': [
                {'name': 'Maya', 'type': 'person'},
              ],
              'relations': <dynamic>[],
              'supersedes': <dynamic>[],
            },
          }),
          200,
        );
      }),
    );

    final patch = await service.extract(
      notebookId: notebookId,
      turnId: 'turn-123',
      extractorVersion: 'gemini/extract_graph/v2',
      text: 'I met Maya for coffee.',
      state: JournalState.empty(),
      mode: 'granular',
      maxRetries: 0,
    );

    expect(calls, 2);
    expect(patch.entities.map((entity) => entity.name), ['Maya']);
  });

  test('does not call the runtime without a signed-in session', () async {
    var called = false;
    final service = ExtractGraphService(
      baseUrl: 'https://runtime.example.com',
      accessTokenProvider: () async => null,
      pseudonyms: testPseudonyms(),
      client: MockClient((request) async {
        called = true;
        return http.Response('{}', 200);
      }),
    );

    await expectLater(
      service.extract(
        notebookId: notebookId,
        turnId: 'turn-123',
        extractorVersion: 'gemini/extract_graph/v2',
        text: 'I met Maya for coffee.',
        state: JournalState.empty(),
        mode: 'granular',
      ),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          'A signed-in session is required',
        ),
      ),
    );
    expect(called, isFalse);
  });

  test('rejects malformed runtime responses', () async {
    final service = ExtractGraphService(
      baseUrl: 'https://runtime.example.com',
      accessTokenProvider: () async => 'signed-user-token',
      pseudonyms: testPseudonyms(),
      client: MockClient((request) async => http.Response('{}', 200)),
    );

    await expectLater(
      service.extract(
        notebookId: notebookId,
        turnId: 'turn-123',
        extractorVersion: 'gemini/extract_graph/v2',
        text: 'I met Maya for coffee.',
        state: JournalState.empty(),
        mode: 'granular',
        maxRetries: 0,
      ),
      throwsA(isA<FormatException>()),
    );
  });

  group('LM-94: the version 3 request', () {
    JournalState withPriya() => JournalState.empty().copyWith(entities: {
          'row-1': entity('row-1', 'Priya Raman'),
        });

    Future<Map<String, dynamic>> send({
      ForgottenText? forgotten,
      FactKeyReader? factKeys,
      String text = 'Priya Raman called about the move.',
    }) async {
      late http.Request captured;
      final service = ExtractGraphService(
        baseUrl: 'https://runtime.example.com',
        accessTokenProvider: () async => 'signed-user-token',
        pseudonyms: testPseudonyms(),
        forgotten: forgotten,
        factKeys: factKeys,
        client: MockClient((request) async {
          captured = request;
          return http.Response(
            jsonEncode({
              'patch': {'entities': <dynamic>[], 'relations': <dynamic>[], 'supersedes': <dynamic>[]},
            }),
            200,
          );
        }),
      );
      await service.extract(
        notebookId: notebookId,
        turnId: 'turn-1',
        extractorVersion: 'gemini/extract_graph/v2',
        text: text,
        state: withPriya(),
        mode: 'granular',
        retrievedEntityIds: const ['row-1'],
        maxRetries: 0,
      );
      return jsonDecode(captured.body) as Map<String, dynamic>;
    }

    test('the body says version 3', () async {
      expect((await send())['version'], 3);
    });

    test('fact keys go on the request\'s own ids, never the notebook\'s, with '
        'names swapped', () async {
      final asked = <List<String>>[];
      final body = await send(factKeys: (ids) async {
        asked.add(ids);
        return [
          (entityId: 'row-1', attribute: 'favourite_food', unit: null),
          (entityId: 'not-in-the-request', attribute: 'ignored', unit: null),
        ];
      });
      // The phone read them by the notebook's real id...
      expect(asked.single, ['row-1']);
      // ...and sent them on the id the request gives that entity.
      final entities = (body['context'] as Map)['entities'] as List;
      final requestId = (entities.single as Map)['id'];
      expect(requestId, isNot('row-1'));
      expect(body['factKeys'], [
        {'entityId': requestId, 'attribute': 'favourite_food'},
      ]);
    });

    test('a fact-key read that fails sends none, and the request still goes',
        () async {
      final body = await send(factKeys: (ids) async => throw StateError('down'));
      expect(body.containsKey('factKeys'), isFalse);
      expect(body['version'], 3);
    });

    test('no reader means no fact keys', () async {
      expect((await send()).containsKey('factKeys'), isFalse);
    });

    test('a forgotten name is redacted on the phone before the request is built',
        () async {
      final body = await send(
        forgotten: SimpleForgottenText(['Dana Whit']),
        text: 'Dana Whit called again about the marathon.',
      );
      expect(body['text'], 'someone called again about the marathon.');
      expect(jsonEncode(body), isNot(contains('Dana')));
    });
  });
}
