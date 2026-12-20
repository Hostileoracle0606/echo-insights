// LM-94: a merged turn is sealed on the phone with the key module and stored
// as ciphertext through commit_notebook's putEncrypted kind. These tests use
// FakeKeyManager (the real key logic, a small Argon2id cost) and a fake
// ciphertext store that makes only the server's own checks (envelope shape,
// key id, row cap, revision, request ledger) and never decrypts.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/crypto/lumen_crypto.dart';
import 'package:lumen/logic/merge.dart';
import 'package:lumen/models/asked_question.dart';
import 'package:lumen/models/entity.dart';
import 'package:lumen/models/graph_patch.dart';
import 'package:lumen/models/journal_state.dart';
import 'package:lumen/services/card_brief_sealing.dart' show byteaFromJson;
import 'package:lumen/services/graph_sealing.dart';
import 'package:lumen/services/key_errors.dart';
import 'package:lumen/services/notebook_commit_service.dart';

import 'support/fake_cipher_server.dart';
import 'support/sealed_phone.dart';

const _patch = GraphPatch(
  entities: [
    EntityPatch(
      name: 'Zebulon Quartz',
      type: EntityType.person,
      description: 'Runs the stall at Fernhill Market.',
      metadata: {'role': 'stallholder'},
      questions: ['Does Zebulon still sell honey?'],
    ),
    EntityPatch(name: 'Fernhill Market', type: EntityType.place),
  ],
  relations: [
    RelationPatch(
        source: 'Zebulon Quartz', target: 'Fernhill Market', label: 'works_at'),
  ],
  supersedes: [],
);

const _turnText = 'I met Zebulon Quartz at Fernhill Market on Saturday.';

void main() {
  group('what the server holds', () {
    test('conversation text reaches the store as ciphertext; memory stays '
        'readable (MVP)', () async {
      final phone = await SealedPhone.create();
      final merged = merge(JournalState.empty(), _turnText, _patch,
          readableIds: true,
          followUp: const FollowUpContent(
              question: 'Does Zebulon still sell honey?',
              reason: 'asked about the stall',
              targetEntityIds: []),
          askedQuestion: const AskedQuestionContent(
              question: 'Did you taste the honey?', targetEntityIds: []));
      final outcome = await phone.commit(merged.change);

      expect(outcome, isA<CommitCommitted>());
      expect((outcome as CommitCommitted).revision, 1);

      // The journal entry, follow-up and asked question: nothing readable
      // anywhere on the wire or in the rows.
      final conversation = '${phone.server.bodies.join()}'
          '${jsonEncode(phone.server.tables['journal_entries'])}'
          '${jsonEncode(phone.server.tables['follow_ups'])}'
          '${jsonEncode(phone.server.tables['asked_questions'])}';
      for (final secret in [
        'on Saturday',
        'I met',
        'asked about the stall',
        'taste the honey',
      ]) {
        expect(conversation, isNot(contains(secret)), reason: secret);
      }
      for (final table in ['journal_entries', 'follow_ups', 'asked_questions']) {
        expect(phone.server.tables[table], hasLength(1));
        expect(phone.server.tables[table]!.values.single['enc_v'], 1);
      }

      // Memory: the entities and relations are readable by the server.
      final entities = phone.server.tables['entities']!.values.toList();
      expect(entities.map((e) => e['name']),
          unorderedEquals(['Zebulon Quartz', 'Fernhill Market']));
      expect(entities.every((e) => e['enc_v'] == 0), isTrue);
      final relation = phone.server.tables['relations']!.values.single;
      expect(relation['label'], 'works_at');
      expect({relation['source_id'], relation['target_id']},
          {'zebulon-quartz', 'fernhill-market'},
          reason: 'ids are the name slugs again, so user_entities merges by id');
    });

    test('the sealed entry carries its turn id (Mem0 erasure), and only with one',
        () async {
      final phone = await SealedPhone.create();
      final change =
          merge(JournalState.empty(), _turnText, _patch, readableIds: true)
              .change;
      final withTurn = await phone.sealer.sealTurn(
          notebookId: notebookId,
          requestId: 'r-turn',
          change: change.withTurnId('turn-7'));
      final entry = (withTurn.toJson()['entry'] as Map);
      expect(entry['turnId'], 'turn-7');
      expect(jsonEncode(entry), isNot(contains('Saturday')));
      final without = await phone.sealer
          .sealTurn(notebookId: notebookId, requestId: 'r-none', change: change);
      expect((without.toJson()['entry'] as Map).containsKey('turnId'), isFalse);
    });

    test('the sealed entry carries readable entity and relation ids, no words',
        () async {
      final phone = await SealedPhone.create();
      final merged = merge(JournalState.empty(), _turnText, _patch,
          readableIds: true);
      await phone.commit(merged.change);
      final sent = jsonDecode(phone.server.bodies.first)['p_change']['entry']
          as Map<String, dynamic>;
      expect(sent['entityIds'], unorderedEquals(['zebulon-quartz', 'fernhill-market']));
      expect(sent['relationIds'], ['zebulon-quartz__works_at__fernhill-market']);
      expect(jsonEncode(sent), isNot(contains('Saturday')));
    });

    test('every envelope passes the server\'s shape rules and its cap', () async {
      final phone = await SealedPhone.create();
      await phone.commit(merge(JournalState.empty(), _turnText, _patch).change);
      const caps = {
        'journal_entries': (8000 + 100 * 64) * 4 + 45,
      };
      final keyId = phone.notebookKeys[notebookId].toString();
      for (final entry in caps.entries) {
        for (final row in phone.server.tables[entry.key]!.values) {
          final envelope = byteaFromJson(row['payload'])!;
          expect(envelope[0], 1, reason: 'envelope version');
          expect(envelope.length, inInclusiveRange(45, entry.value));
          expect(KeyId(envelope.sublist(1, 17)).toString(), keyId);
          expect(row['key_id'], keyId);
        }
      }
    });

    test('a row opens only in its own context', () async {
      final phone = await SealedPhone.create();
      await phone.commit(merge(JournalState.empty(), _turnText, _patch).change);
      final entry = phone.server.tables['journal_entries']!.values.single;
      final text = await phone.open('journal_entries', entry, 'entry');
      expect(jsonDecode(text)['text'], _turnText);
      // The same ciphertext presented as another row, table or field set.
      expect(
          () => phone.open('journal_entries', entry, 'entry', asId: 'other-id'),
          throwsA(isA<KeyManagementException>()));
      expect(() => phone.open('follow_ups', entry, 'follow_up'),
          throwsA(isA<KeyManagementException>()));
      expect(() => phone.open('journal_entries', entry, 'asked_question'),
          throwsA(isA<KeyManagementException>()));
    });
  });

  group('reading it back', () {
    test('the notebook opens to the state the merge made', () async {
      final phone = await SealedPhone.create();
      final merged = merge(
        JournalState.empty(),
        _turnText,
        _patch,
        followUp: const FollowUpContent(
            question: 'How was the market?', reason: 'came up', targetEntityIds: []),
        askedQuestion: const AskedQuestionContent(
            question: 'Did you buy honey?', targetEntityIds: []),
      );
      await phone.commit(merged.change);

      final snapshot = (await phone.service.getNotebookSnapshot(notebookId))!;
      expect(snapshot.revision, 1);
      final names = {
        for (final e in snapshot.state.entities.values) e.id: e,
      };
      expect(names.keys, unorderedEquals(merged.next.entities.keys));
      final zebulon = names.values.singleWhere((e) => e.name == 'Zebulon Quartz');
      final original = merged.next.entities[zebulon.id]!;
      expect(zebulon.description, original.description);
      expect(zebulon.metadata, {'role': 'stallholder'});
      expect(zebulon.questions, ['Does Zebulon still sell honey?']);
      expect(zebulon.mentions, 1);
      expect(zebulon.firstSeen, original.firstSeen);

      final relation = snapshot.state.relations.values.single;
      expect(relation.label, 'works_at');
      expect(names[relation.source]!.name, 'Zebulon Quartz');
      expect(names[relation.target]!.name, 'Fernhill Market');

      final entry = snapshot.state.entries.single;
      expect(entry.text, _turnText);
      expect(entry.id, merged.entryId);
      expect(entry.entityIds, unorderedEquals(merged.next.entities.keys));
      expect(entry.relationIds, [relation.id]);

      expect(snapshot.state.followUps.single.question, 'How was the market?');
      expect(snapshot.askedQuestions.single.question, 'Did you buy honey?');
    });

    test('a notebook that is not found reads as null', () async {
      final phone = await SealedPhone.create();
      final sealer = GraphSealer(
        keys: phone.keys,
        notebookKey: (_) async => throw StateError('unused'),
        userId: () => userId,
        rows: phone.server.rows,
        revision: (_) async => null,
      );
      expect(await sealer.readSnapshot(notebookId), isNull);
    });

    test('a legacy plaintext row (enc_v 0) is read from its columns', () async {
      final phone = await SealedPhone.create();
      final sealer = GraphSealer(
        keys: phone.keys,
        // A notebook with only plaintext rows must not create a key.
        notebookKey: (_) async => throw StateError('no key should be made'),
        userId: () => userId,
        rows: (table, nb) async => table == 'entities'
            ? [
                {
                  'id': 'maya',
                  'enc_v': 0,
                  'name': 'Maya',
                  'type': 'person',
                  'description': 'A friend.',
                  'description_source': 'user',
                  'metadata': {'k': 'v'},
                  'mentions': 3,
                  'first_seen': '2026-08-21T00:00:00+00:00',
                  'last_seen': '2026-08-22T00:00:00+00:00',
                  'questions': null,
                }
              ]
            : [],
        revision: (_) async => 4,
      );
      final snapshot = (await sealer.readSnapshot(notebookId))!;
      final maya = snapshot.state.entities['maya']!;
      expect(maya.name, 'Maya');
      expect(maya.descriptionSource, 'user');
      expect(maya.mentions, 3);
      expect(snapshot.revision, 4);
    });
  });

  test('a phone with no key for the account says so with a typed error, not a '
      'connection failure', () async {
    final phone = await SealedPhone.create();
    await phone.commit(merge(JournalState.empty(), _turnText, _patch).change);
    final newPhone = GraphSealer(
      keys: FakeKeyManager(),
      notebookKey: (_) async => throw StateError('unused'),
      userId: () => userId,
      rows: phone.server.rows,
      revision: (_) async => 1,
    );
    await expectLater(
        newPhone.readSnapshot(notebookId), throwsA(isA<KeysMissingException>()));
  });

  group('retries and idempotency (LM-102 pattern, as LM-93 did)', () {
    test('a lost response: the retry sends the same bytes and commits once',
        () async {
      final phone = await SealedPhone.create();
      final change = merge(JournalState.empty(), _turnText, _patch).change;
      phone.server.dropNextResponse = true;

      await expectLater(phone.commit(change, expectedRevision: 0),
          throwsA(anything));
      expect(phone.server.revision, 1, reason: 'the server did commit');
      expect(phone.pending.changes, hasLength(1),
          reason: 'the sealed bytes are kept until the save is answered');

      // The retry: the same change object, the same request id.
      final outcome = await phone.commit(change, expectedRevision: 0);
      expect(outcome, isA<CommitCommitted>());
      expect((outcome as CommitCommitted).revision, 1,
          reason: 'the ledger hands back the first outcome');
      expect(phone.server.commitCalls, 2);
      expect(phone.server.bodies[0], phone.server.bodies[1],
          reason: 'identical bytes on the wire');
      expect(phone.server.tables['journal_entries'], hasLength(1));
      expect(phone.pending.changes, isEmpty, reason: 'answered, so dropped');
    });

    test('sealing the same request id twice returns the first bytes, whatever '
        'the change now says', () async {
      final phone = await SealedPhone.create();
      final first = merge(JournalState.empty(), _turnText, _patch).change;
      final other = merge(JournalState.empty(), 'Something else entirely.', _patch).change;
      final a = await phone.sealer
          .sealTurn(notebookId: notebookId, requestId: 'r', change: first);
      final b = await phone.sealer
          .sealTurn(notebookId: notebookId, requestId: 'r', change: other);
      expect(jsonEncode(b.toJson()), jsonEncode(a.toJson()));
      // After release a fresh seal differs (a new random nonce).
      await phone.sealer.release(notebookId, 'r');
      final c = await phone.sealer
          .sealTurn(notebookId: notebookId, requestId: 'r', change: first);
      expect(jsonEncode(c.toJson()), isNot(jsonEncode(a.toJson())));
    });

    test('the sealed change is on disk before it is sent', () async {
      final phone = await SealedPhone.create();
      await phone.sealer.sealTurn(
        notebookId: notebookId,
        requestId: 'r',
        change: merge(JournalState.empty(), _turnText, _patch).change,
      );
      expect(phone.pending.changes.keys,
          [GraphSealer.pendingId(notebookId, 'r')]);
      // The pending record holds no conversation text (memory is readable).
      expect(phone.pending.changes.values.single, isNot(contains('Saturday')));
    });

    test('a commit has pending bytes from sealing until it is answered, and '
        'only for its own notebook and request id', () async {
      final phone = await SealedPhone.create();
      final change = merge(JournalState.empty(), _turnText, _patch).change;
      expect(await phone.sealer.hasPending(notebookId, 'r'), isFalse);
      await phone.sealer.sealTurn(notebookId: notebookId, requestId: 'r', change: change);
      expect(await phone.sealer.hasPending(notebookId, 'r'), isTrue);
      expect(await phone.sealer.hasPending(notebookId, 'other'), isFalse);
      expect(await phone.sealer.hasPending('another-notebook', 'r'), isFalse);
      await phone.sealer.release(notebookId, 'r');
      expect(await phone.sealer.hasPending(notebookId, 'r'), isFalse);

      await phone.sealer.sealTurn(notebookId: notebookId, requestId: 'r2', change: change);
      await phone.sealer.clearPending();
      expect(await phone.sealer.hasPending(notebookId, 'r2'), isFalse);
    });

    test('reading a pending change: a file that is absent is null, an I/O error '
        'is NOT null (hasPending and sealTurn must not disagree)', () async {
      final dir = Directory.systemTemp.createTempSync('lumen-pending-read-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final store = FilePendingChangeStore(directoryProvider: () async => dir);
      expect(await store.read('commit-nb-absent'), isNull);
      await store.write('commit-nb-r', '{}');
      expect(await store.read('commit-nb-r'), '{}');
      // A directory where the file should be: it exists but cannot be read.
      Directory('${dir.path}/pending_sealed/commit-nb-bad.json')
          .createSync(recursive: true);
      await expectLater(store.read('commit-nb-bad'), throwsA(isA<FileSystemException>()));
    });

    test('a file store ignores files that are not commits and clears them all',
        () async {
      final dir = Directory.systemTemp.createTempSync('lumen-pending-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final store = FilePendingChangeStore(directoryProvider: () async => dir);
      await store.write('commit-nb-r', '{}');
      expect(await store.read('commit-nb-r'), '{}');
      await store.clear();
      expect(await store.read('commit-nb-r'), isNull);
      expect(Directory('${dir.path}/pending_sealed').existsSync(), isFalse);
    });

    test('a conflict drops the sealed bytes; the rebase seals again under the '
        'same request id', () async {
      final phone = await SealedPhone.create(server: FakeCipherServer(revision: 5));
      final first = merge(JournalState.empty(), _turnText, _patch).change;
      final conflict = await phone.commit(first, expectedRevision: 0);
      expect(conflict, isA<CommitConflict>());
      expect(phone.pending.changes, isEmpty);
      expect(phone.server.ledger, isEmpty, reason: 'a conflict writes no ledger row');

      // The rebased merge differs; it still commits under the original id.
      final rebased = merge(JournalState.empty(), _turnText, _patch,
              userDescription: (_) => null)
          .change;
      final outcome = await phone.commit(rebased, expectedRevision: 5);
      expect(outcome, isA<CommitCommitted>());
      expect((outcome as CommitCommitted).revision, 6);
    });

    test('the same request id with different content is refused by the ledger',
        () async {
      final phone = await SealedPhone.create();
      await phone.commit(merge(JournalState.empty(), _turnText, _patch).change,
          expectedRevision: 0);
      // Someone re-seals under the same id after the first was answered.
      final again = await phone.commit(
          merge(JournalState.empty(), 'Another turn.', _patch).change,
          expectedRevision: 0);
      expect(again, isA<CommitRejected>());
      expect((again as CommitRejected).code, 'requestIdReused');
    });

    test('a change the merge has not been through is refused before anything '
        'is sent', () async {
      final phone = await SealedPhone.create();
      final outcome = await phone.commit(const ApplyTurnChange(
        entryText: 'x',
        entryEntityIds: [],
        entryRelationIds: [],
        entities: [],
        relations: [],
      ));
      expect(outcome, isA<CommitRejected>());
      expect((outcome as CommitRejected).code, 'invalidChange');
      expect(phone.server.commitCalls, 0);
    });

    test('a restored prepared commit (JSON from the turn journal) seals the '
        'same rows', () async {
      final phone = await SealedPhone.create();
      final change = merge(JournalState.empty(), _turnText, _patch).change;
      final restored = ApplyTurnChange.fromJson(
          jsonDecode(jsonEncode(change.toJson())) as Map<String, dynamic>);
      expect(restored.entryId, change.entryId);
      expect(restored.entities.map((e) => e.id), change.entities.map((e) => e.id));
      await phone.commit(restored, expectedRevision: 0);
      expect(phone.server.tables['journal_entries']!.keys, [change.entryId]);
    });
  });

  group('the 30-question trim', () {
    test('questions pushed out of the newest 30 are deleted in the same commit',
        () async {
      final phone = await SealedPhone.create();
      final old = [
        for (var i = 0; i < 30; i++)
          AskedQuestion(
            id: '00000000-0000-4000-8000-${i.toString().padLeft(12, '0')}',
            question: 'Old $i?',
            targetEntityIds: const [],
            askedAt: DateTime.utc(2026, 1, 1).add(Duration(days: i)),
          ),
      ];
      // The notebook already holds them (as ciphertext rows).
      for (final q in old) {
        phone.server.tables['asked_questions']![q.id] = {'id': q.id, 'enc_v': 1};
      }
      final merged = merge(
        JournalState.empty(),
        _turnText,
        _patch,
        askedQuestion: const AskedQuestionContent(
            question: 'Newest?', targetEntityIds: []),
        askedQuestions: old,
      );
      await phone.commit(merged.change);
      // The oldest one went; the new one came in.
      expect(phone.server.tables['asked_questions'], hasLength(30));
      expect(phone.server.tables['asked_questions']!.containsKey(old.first.id),
          isFalse);
      expect(merged.change.deleteAskedQuestionIds, [old.first.id]);
    });
  });
}
