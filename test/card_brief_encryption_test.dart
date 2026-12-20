// LM-93: the closing card and the brief are sealed on the phone with the key
// module and saved as ciphertext. These tests use FakeKeyManager (the real
// key logic with a small Argon2id cost) and check what reaches the database
// RPCs: an envelope that passes the server's shape rules, the same bytes on a
// retry, and a round trip back to the original text.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lumen/crypto/lumen_crypto.dart';
import 'package:lumen/logic/forget_redaction.dart';
import 'package:lumen/services/card_brief_sealing.dart';
import 'package:lumen/services/model_inputs.dart';
import 'package:lumen/services/pseudonym_service.dart';
import 'package:lumen/services/session_brief_service.dart';
import 'package:lumen/services/session_card_service.dart';

import 'support/pseudonyms.dart';
import 'support/test_sealer.dart';

const notebookId = '8e03b8f4-4f20-4df3-8398-d854adc32b14';

/// The server's shape rules (supabase: `_enc_envelope_ok`,
/// `_enc_envelope_key`): version byte 1, the key id at bytes 1 to 16, at least
/// 45 bytes (29 of header, 16 of tag), and within the cap for its kind.
void expectServerAccepts(Uint8List envelope, String keyId, int cap) {
  expect(envelope[0], 1, reason: 'envelope version');
  expect(envelope.length, greaterThanOrEqualTo(45));
  expect(envelope.length, lessThanOrEqualTo(cap));
  expect(KeyId(envelope.sublist(1, 17)).toString(), keyId,
      reason: 'the key id inside the envelope is the key id sent');
}

// The caps in 20261125000000_encryption_key_tables.sql (_enc_cap).
const cardCap = 65536 + 45;
const briefCap = (10 * 500 + 1000 + 160) * 4 + 45;
const audioCap = 2097152 + 45;

http.Response json(Object body, [int status = 200]) => http.Response(
      jsonEncode(body),
      status,
      headers: {'content-type': 'application/json'},
    );

void main() {
  late TestSealer ts;
  setUp(() async => ts = await TestSealer.create());

  group('the card', () {
    const turns = <InputTurn>[
      (speaker: 'user', text: 'Priya Raman is moving away.', spokenAt: null),
    ];
    final priya = entity('priya-raman', 'Priya Raman');

    // Returns the card the runtime writes: stand-in names, entity keys.
    Map<String, dynamic> runtimeCard(Map<String, dynamic> body) {
      final candidate = (body['candidates'] as List).first as Map;
      final fake = candidate['name'];
      return {
        'version': 1,
        'notebookId': notebookId,
        'conversationMode': 'just_talk',
        'sourceRevision': body['sourceRevision'],
        'generatedAt': '2026-12-13T10:00:00.000Z',
        'title': "$fake's move",
        'summary': 'You talked about $fake moving away.',
        'remember': [
          {
            'entityId': candidate['key'],
            'name': fake,
            'type': 'person',
            'note': '$fake is moving.',
            'isNew': true,
          },
        ],
        'notes': ['$fake is moving; you will help her pack.'],
      };
    }

    ({
      SessionCardService service,
      List<Map<String, dynamic>> saves,
      List<http.Request> posts,
    }) build({
      required List<Object> saveResults,
      ForgetRedactor? forgotten,
      PseudonymService? pseudonyms,
    }) {
      final saves = <Map<String, dynamic>>[];
      final posts = <http.Request>[];
      final results = [...saveResults];
      final service = SessionCardService(
        baseUrl: 'https://runtime.test',
        accessTokenProvider: () async => 'tok',
        retryBaseDelay: Duration.zero,
        inputs: FixedInputs(
          cardInput: CardInput(
            revision: 7,
            turns: turns,
            candidates: [priya],
            newEntityIds: {'priya-raman'},
          ),
        ),
        pseudonyms: pseudonyms ?? testPseudonyms(),
        sealer: ts.sealer,
        forgotten: forgotten,
        rpc: (fn, [params]) async {
          if (fn == 'save_session_card_enc') {
            saves.add(params!);
            final next = results.removeAt(0);
            if (next is Exception) throw next;
            return next;
          }
          throw StateError('unexpected rpc $fn');
        },
        client: MockClient((request) async {
          posts.add(request);
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          return json({'status': 'ready', 'card': runtimeCard(body)});
        }),
      );
      return (service: service, saves: saves, posts: posts);
    }

    const saved = {'status': 'saved', 'stored': true, 'sourceRevision': 7};

    test(
        'the device seals the card; the RPC gets an envelope the server accepts',
        () async {
      final b = build(saveResults: [saved]);
      final card = await b.service.close(notebookId);

      final save = b.saves.single;
      // Only ciphertext and its key id: no card JSON, title or summary.
      expect(save.keys.toSet(),
          {'p_notebook_id', 'p_source_revision', 'p_key_id', 'p_payload'});
      expect(save['p_source_revision'], 7);
      expect(save['p_key_id'], ts.notebookKeys[notebookId].toString());
      final envelope = byteaFromJson(save['p_payload'])!;
      expectServerAccepts(envelope, save['p_key_id'] as String, cardCap);
      // The ciphertext carries no plaintext, real or stand-in.
      final asText = utf8.decode(envelope, allowMalformed: true);
      expect(asText, isNot(contains('Priya')));
      expect(asText, isNot(contains('moving')));
      expect(card!.title, "Priya Raman's move");
    });

    test('a round trip decrypts back to the original card, with real names',
        () async {
      final b = build(saveResults: [saved]);
      final card = await b.service.close(notebookId);

      final opened = await ts.openSavedCard(b.saves.single);
      expect(opened['title'], "Priya Raman's move");
      expect(opened['summary'], 'You talked about Priya Raman moving away.');
      expect(
          opened['notes'], ['Priya Raman is moving; you will help her pack.']);
      final item = (opened['remember'] as List).single as Map;
      expect(item['entityId'], 'priya-raman');
      expect(item['name'], 'Priya Raman');
      expect(item['note'], 'Priya Raman is moving.');
      expect(item['isNew'], isTrue);
      expect(card!.notes, opened['notes']);
    });

    test('a ciphertext bound to this notebook cannot be read as another',
        () async {
      final b = build(saveResults: [saved]);
      await b.service.close(notebookId);
      final params = {...b.saves.single, 'p_notebook_id': 'another-notebook'};
      await expectLater(
        ts.openSavedCard(params),
        throwsA(isA<KeyManagementException>()),
      );
    });

    test('a retry replays identical ciphertext and asks the model once',
        () async {
      // The first save fails in transit; the second answers.
      final b = build(saveResults: [
        Exception('network down'),
        saved,
      ]);
      await expectLater(b.service.close(notebookId), throwsException);
      final firstBytes = b.saves.single['p_payload'];
      expect(ts.pending.records, hasLength(1),
          reason: 'sealed once, kept until the save is answered');

      final card = await b.service.close(notebookId);
      expect(b.saves, hasLength(2));
      expect(b.saves[1]['p_payload'], firstBytes,
          reason: 'same bytes, same nonce');
      expect(b.saves[1]['p_key_id'], b.saves[0]['p_key_id']);
      expect(b.posts, hasLength(1), reason: 'the model was not asked again');
      expect(ts.pending.records, isEmpty, reason: 'answered: nothing waits');
      // The card is read back from the server's copy.
      expect(card, isNull, reason: 'no reader here: the caller reads it back');
    });

    test('a different encryption would differ: fresh seals have fresh nonces',
        () async {
      final first =
          await ts.sealer.sealCard(notebookId, 7, {'title': 'x'}, draft: false);
      await ts.sealer.forgetCard(notebookId, 7, draft: false);
      final second =
          await ts.sealer.sealCard(notebookId, 7, {'title': 'x'}, draft: false);
      expect(first.payload, isNot(second.payload));
    });

    test('a pending record survives a new service (a relaunch)', () async {
      final b = build(saveResults: [Exception('crash')]);
      await expectLater(b.service.close(notebookId), throwsException);
      final b2 = build(saveResults: [saved]);
      await b2.service.close(notebookId);
      expect(b2.posts, isEmpty,
          reason: 'the model is not asked after a relaunch');
      expect(b2.saves.single['p_payload'], b.saves.single['p_payload']);
    });

    test('a stale answer drops the sealed card; the next pass seals afresh',
        () async {
      final b = build(saveResults: [
        {'status': 'stale', 'currentRevision': 8},
        saved,
      ]);
      await b.service.close(notebookId);
      expect(b.posts, hasLength(2));
      expect(b.saves[0]['p_payload'], isNot(b.saves[1]['p_payload']));
    });

    test('a draft is sealed under its own id and saved as a draft', () async {
      final b = build(saveResults: [saved]);
      await b.service.draft(notebookId);
      expect(b.saves.single['p_draft'], isTrue);
      final envelope = byteaFromJson(b.saves.single['p_payload'])!;
      expectServerAccepts(
          envelope, b.saves.single['p_key_id'] as String, cardCap);
    });

    test('keyReused: already done, the pending ciphertext is dropped',
        () async {
      final b = build(saveResults: [
        {'status': 'rejected', 'code': 'keyReused'},
      ]);
      await b.service.close(notebookId);
      expect(ts.pending.records, isEmpty);
    });

    test('a forgotten name is redacted on the phone before anything is sent',
        () async {
      final forgotten = ForgetRedactor()..add('sam', ['Samantha']);
      final b = build(saveResults: [saved], forgotten: forgotten);
      // The turn names a forgotten person the name map does not know.
      final service = SessionCardService(
        baseUrl: 'https://runtime.test',
        accessTokenProvider: () async => 'tok',
        retryBaseDelay: Duration.zero,
        inputs: FixedInputs(
          cardInput: const CardInput(
            revision: 7,
            turns: [
              (
                speaker: 'user',
                text: 'Samantha called me about Dinner.',
                spokenAt: null
              ),
            ],
            candidates: [],
          ),
        ),
        pseudonyms: testPseudonyms(),
        sealer: ts.sealer,
        forgotten: forgotten,
        rpc: (fn, [params]) async => fn == 'save_session_card_enc'
            ? saved
            : throw StateError('unexpected rpc $fn'),
        client: MockClient((request) async {
          b.posts.add(request);
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          return json({
            'status': 'ready',
            'card': {
              ...runtimeCard({
                'sourceRevision': 7,
                'candidates': [
                  {'name': 'Someone', 'key': 'k'}
                ]
              }),
              'remember': <Object>[],
              'notes': ['kept ${(body['turns'] as List).length} turn'],
            },
          });
        }),
      );
      await service.close(notebookId);
      final sent = b.posts.single.body;
      expect(sent, isNot(contains('Samantha')));
      expect(sent, contains('someone'));
    });
  });

  group('the brief', () {
    final input = BriefInput(
      revision: 7,
      turns: const [
        (
          speaker: 'user',
          text: 'Priya Raman is moving away.',
          spokenAt: '2026-12-13T09:00:00Z'
        ),
      ],
      previous: null,
      followUps: const [],
      questions: const [],
      topEntities: const [(name: 'Priya Raman', type: 'person')],
      entities: [entity('priya-raman', 'Priya Raman')],
    );
    final pcm = Uint8List.fromList(List.generate(480, (i) => i % 251));

    ({
      SessionBriefService service,
      List<Map<String, dynamic>> saves,
      List<Map<String, dynamic>> posts,
      List<String> registered,
    }) build({
      required List<Object> saveResults,
      List<Map<String, dynamic>?> storedRows = const [],
    }) {
      final saves = <Map<String, dynamic>>[];
      final posts = <Map<String, dynamic>>[];
      final registered = <String>[];
      final results = [...saveResults];
      final service = SessionBriefService(
        baseUrl: 'https://runtime.test',
        accessTokenProvider: () async => 'tok',
        inputs: FixedInputs(briefInput: input),
        pseudonyms: testPseudonyms(),
        sealer: ts.sealer,
        registerUserDataKey: () async => registered.add('user_data'),
        rpc: (fn, [params]) async {
          if (fn == 'save_session_brief_enc') {
            saves.add(params!);
            final next = results.removeAt(0);
            if (next is Exception) throw next;
            return next;
          }
          if (fn == 'get_brief_status') {
            return {'status': 'absent', 'currentRevision': 7};
          }
          throw StateError('unexpected rpc $fn');
        },
        client: MockClient((request) async {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          posts.add(body);
          if (body['speak'] != null) {
            return json({
              'status': 'ready',
              'audioBase64': base64Encode(pcm),
              'sampleRate': 24000,
              'openingLine': (body['speak'] as Map)['openingLine'],
              'sourceRevision': 7,
            });
          }
          final fake = ((body['topEntities'] as List).single as Map)['name'];
          return json({
            'status': 'ready',
            'sourceRevision': 7,
            'speakToken': 'ticket',
            'brief': {
              'focus': ['$fake is moving away'],
              'openingThread': "$fake's move",
              'openingLine': "Hey, how is $fake's move going?",
            },
          });
        }),
      );
      return (
        service: service,
        saves: saves,
        posts: posts,
        registered: registered
      );
    }

    const saved = {'status': 'saved'};

    test(
        'the device seals the brief and its audio; the RPC gets envelopes the server accepts',
        () async {
      final b = build(saveResults: [saved]);
      await b.service.requestBrief(notebookId);

      final save = b.saves.single;
      expect(save.keys.toSet(), {
        'p_notebook_id',
        'p_source_revision',
        'p_key_id',
        'p_payload',
        'p_audio',
        'p_sample_rate',
      });
      expect(save['p_key_id'], ts.keys.userDataKeyId.toString(),
          reason: 'the brief is sealed under the user-data key');
      expect(save['p_source_revision'], 7);
      expect(save['p_sample_rate'], 24000);
      expectServerAccepts(byteaFromJson(save['p_payload'])!,
          save['p_key_id'] as String, briefCap);
      expectServerAccepts(byteaFromJson(save['p_audio'])!,
          save['p_key_id'] as String, audioCap);
      // The audio's ciphertext is the audio's length plus 45 bytes.
      expect(byteaFromJson(save['p_audio'])!.length, pcm.length + 45);
      expect(jsonEncode(save), isNot(contains('Priya')));
    });

    test('a round trip decrypts back to the original brief and audio',
        () async {
      final b = build(saveResults: [saved]);
      await b.service.requestBrief(notebookId);

      final opened = await ts.openSavedBrief(b.saves.single);
      expect(opened, {
        'focus': ['Priya Raman is moving away'],
        'openingThread': "Priya Raman's move",
        'openingLine': "Hey, how is Priya Raman's move going?",
      });
      expect(await ts.openSavedAudio(b.saves.single), pcm);
    });

    test('the real opening line goes to the speak step, and only there',
        () async {
      final b = build(saveResults: [saved]);
      await b.service.requestBrief(notebookId);
      final write = b.posts.first;
      expect(jsonEncode(write), isNot(contains('Priya')));
      expect(
        (b.posts.last['speak'] as Map)['openingLine'],
        "Hey, how is Priya Raman's move going?",
      );
    });

    test(
        'a retry replays identical ciphertext (text and audio) without new model calls',
        () async {
      final b = build(saveResults: [Exception('offline'), saved]);
      await expectLater(b.service.requestBrief(notebookId), throwsException);
      expect(b.posts, hasLength(2), reason: 'write and speak');

      await b.service.requestBrief(notebookId);
      expect(b.posts, hasLength(2), reason: 'no new model or speech call');
      expect(b.saves, hasLength(2));
      expect(b.saves[1]['p_payload'], b.saves[0]['p_payload']);
      expect(b.saves[1]['p_audio'], b.saves[0]['p_audio']);
      expect(ts.pending.records, isEmpty);
    });

    test(
        'the first save names a key the server has not met: it registers it, once',
        () async {
      final b = build(saveResults: [
        {'status': 'rejected', 'code': 'unknownKey'},
        saved,
      ]);
      await b.service.requestBrief(notebookId);
      expect(b.registered, ['user_data']);
      expect(b.saves, hasLength(2));
      expect(b.saves[1]['p_payload'], b.saves[0]['p_payload']);
    });

    test('a line that could not be spoken is saved without audio', () async {
      final b = build(saveResults: [saved]);
      // A line longer than the speak step takes once the real name is back.
      final service = SessionBriefService(
        baseUrl: 'https://runtime.test',
        accessTokenProvider: () async => 'tok',
        inputs: FixedInputs(briefInput: input),
        pseudonyms: testPseudonyms(),
        sealer: ts.sealer,
        rpc: (fn, [params]) async {
          if (fn == 'save_session_brief_enc') {
            b.saves.add(params!);
            return saved;
          }
          return {'status': 'absent', 'currentRevision': 7};
        },
        client: MockClient((request) async {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          final fake = ((body['topEntities'] as List).single as Map)['name'];
          return json({
            'status': 'ready',
            'sourceRevision': 7,
            'speakToken': 'ticket',
            'brief': {
              'focus': <String>[],
              'openingThread': '',
              'openingLine': '$fake ${'x' * 195}',
            },
          });
        }),
      );
      await service.requestBrief(notebookId);
      expect(b.saves.single['p_audio'], isNull);
      expect(b.saves.single['p_sample_rate'], 24000);
    });

    test('load opens an encrypted row; the RPC would only hand back ciphertext',
        () async {
      final b = build(saveResults: [saved]);
      await b.service.requestBrief(notebookId);
      final saveArgs = b.saves.single;
      final row = {
        'enc_v': 1,
        'source_notebook_id': notebookId,
        'source_revision': 7,
        'created_at': '2026-12-13T10:00:00.123456+00:00',
        'played_at': null,
        'sample_rate': 24000,
        'payload': saveArgs['p_payload'],
        'audio': saveArgs['p_audio'],
      };
      final service = SessionBriefService(
        baseUrl: 'https://runtime.test',
        accessTokenProvider: () async => 'tok',
        inputs: FixedInputs(),
        pseudonyms: testPseudonyms(),
        sealer: ts.sealer,
        readBriefRow: () async => row,
        // What the server's function returns for an encrypted row: ciphertext
        // where the audio should be, and no text.
        rpc: (fn, [params]) async => {
          'returning': true,
          'brief': {
            'focus': null,
            'openingThread': null,
            'openingLine': null,
            'createdAt': row['created_at'],
            'playedAt': null,
            'sampleRate': 24000,
            'audioBase64': 'AAAA',
          },
        },
      );
      final state = await service.load();
      expect(state.returning, isTrue);
      expect(state.brief!.openingLine, "Hey, how is Priya Raman's move going?");
      expect(state.brief!.focus, ['Priya Raman is moving away']);
      expect(state.brief!.pcm, pcm);
      expect(state.brief!.sampleRate, 24000);
    });

    test(
        'the previous brief the model carries forward is read from the encrypted row',
        () async {
      final sealed = await ts.sealer.sealBrief(
        'older-notebook',
        3,
        {
          'focus': ['Moving boxes'],
          'openingThread': 'Boxes',
          'openingLine': 'Hi',
        },
      );
      final row = {
        'enc_v': 1,
        'payload': byteaLiteral(sealed.payload),
        'audio': null,
      };
      await ts.sealer.forgetBrief('older-notebook', 3);
      final posts = <Map<String, dynamic>>[];
      final service = SessionBriefService(
        baseUrl: 'https://runtime.test',
        accessTokenProvider: () async => 'tok',
        inputs: FixedInputs(briefInput: input),
        pseudonyms: testPseudonyms(),
        sealer: ts.sealer,
        readBriefRow: () async => row,
        rpc: (fn, [params]) async => {'status': 'absent', 'currentRevision': 7},
        client: MockClient((request) async {
          posts.add(jsonDecode(request.body) as Map<String, dynamic>);
          return json({'status': 'unchanged'});
        }),
      );
      await service.requestBrief(notebookId);
      expect(posts.first['previous'], {
        'focus': ['Moving boxes'],
        'openingThread': 'Boxes',
      });
    });
  });

  group('reading a stored card', () {
    test(
        'an encrypted row opens with the notebook key; a plaintext row is read as it is',
        () async {
      final card = {
        'version': 1,
        'notebookId': notebookId,
        'conversationMode': 'just_talk',
        'sourceRevision': 7,
        'generatedAt': '2026-12-13T10:00:00.000Z',
        'title': 'A slower week',
        'summary': 'You talked.',
        'remember': <Object>[],
        'notes': ['One.'],
      };
      final sealed =
          await ts.sealer.sealCard(notebookId, 7, card, draft: false);
      Map<String, dynamic>? row = {
        'enc_v': 1,
        'card': <String, dynamic>{},
        'payload': byteaLiteral(sealed.payload),
      };
      final service = SessionCardService(
        baseUrl: 'https://runtime.test',
        accessTokenProvider: () async => 'tok',
        inputs: FixedInputs(),
        pseudonyms: testPseudonyms(),
        sealer: ts.sealer,
        rpc: (fn, [params]) async => throw StateError('no rpc'),
        readCard: (_) async => row,
      );
      expect((await service.load(notebookId))!.title, 'A slower week');
      row = {'enc_v': 0, 'card': card, 'payload': null};
      expect((await service.load(notebookId))!.title, 'A slower week');
      row = null;
      expect(await service.load(notebookId), isNull);
    });
  });

  group('the pending store', () {
    test('a record survives JSON, and unreadable files are ignored', () {
      final record = SealedRecord(
        revision: 3,
        keyId: KeyId.random(),
        payload: Uint8List.fromList([1, 2, 3]),
        audio: Uint8List.fromList([4, 5]),
        sampleRate: 16000,
      );
      final back =
          SealedRecord.fromJson(jsonDecode(jsonEncode(record.toJson())))!;
      expect(back.revision, 3);
      expect(back.keyId, record.keyId);
      expect(back.payload, record.payload);
      expect(back.audio, record.audio);
      expect(back.sampleRate, 16000);
      expect(SealedRecord.fromJson({'revision': 'x'}), isNull);
      expect(SealedRecord.fromJson('nope'), isNull);
    });

    test('bytea literals round trip', () {
      final bytes = Uint8List.fromList([0, 1, 254, 255]);
      expect(byteaLiteral(bytes), r'\x0001feff');
      expect(byteaFromJson(r'\x0001feff'), bytes);
      expect(byteaFromJson('0001'), isNull);
      expect(byteaFromJson(r'\xzz'), isNull);
      expect(byteaFromJson(null), isNull);
    });
  });
}
