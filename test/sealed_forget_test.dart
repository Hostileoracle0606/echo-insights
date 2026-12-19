// MVP item 5: Forget on ciphertext. The server cannot read a sealed row, so
// the phone opens, redacts ("someone"), reseals and uploads in one call.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/logic/forgotten_text.dart';
import 'package:lumen/logic/merge.dart';
import 'package:lumen/logic/turn_state.dart';
import 'package:lumen/models/entity.dart';
import 'package:lumen/models/graph_patch.dart';
import 'package:lumen/models/journal_state.dart';
import 'package:lumen/services/card_brief_sealing.dart' show byteaFromJson;
import 'package:lumen/services/conversation_state_service.dart';
import 'package:lumen/services/notebook_commit_service.dart';
import 'package:lumen/services/memory_control_service.dart' show ForgetPreview;
import 'package:lumen/services/sealed_forget_service.dart';
import 'package:lumen/services/transcript_store.dart';

import 'support/sealed_phone.dart';

const _said = 'My sister Priyanka Rao is moving to Lisbon in March.';
const _other = 'The weather was lovely on Sunday.';

ConversationTurn _turn(String id, String text, int s) => ConversationTurn(
      turnId: id,
      role: Speaker.user,
      text: text,
      createdAt: DateTime.utc(2026, 12, 18, 9, 0, s).toIso8601String(),
      startedAt: DateTime.utc(2026, 12, 18, 9, 0, s).toIso8601String(),
      input: TurnInput.voice,
    );

Future<(SealedPhone, SealedForgetService)> _setup() async {
  final phone = await SealedPhone.create();
  final store =
      SupabaseTranscriptStore(phone.server.supabase, sealer: phone.sealer);
  await store.save(notebookId, _turn('t1', _said, 1));
  await store.save(notebookId, _turn('t2', _other, 2));
  await store.save(notebookId, _turn('t3', 'Priyanka Rao called again.', 3));
  final merged = merge(
    JournalState.empty(),
    _said,
    const GraphPatch(
      entities: [EntityPatch(name: 'Priyanka Rao', type: EntityType.person)],
      relations: [],
      supersedes: [],
    ),
    readableIds: true,
    followUp: const FollowUpContent(
        question: 'How does Priyanka Rao feel about the move?',
        reason: 'sister is leaving',
        targetEntityIds: ['priyanka-rao']),
    askedQuestion: const AskedQuestionContent(
        question: 'Is Priyanka Rao happy?', targetEntityIds: []),
  );
  await phone.commit(merged.change);
  await ConversationStateService(phone.server.supabase, sealer: phone.sealer)
      .save(notebookId, {'note': 'Priyanka Rao is moving'});
  final service = SealedForgetService(
    readRows: (table, columns) async => [
      for (final row in phone.server.tables[table]!.values)
        {'notebook_id': notebookId, ...row}
    ],
    rewrite: (rows) async {
      final response = await phone.server.supabase
          .rpc('rewrite_sealed_rows', params: {'p_rows': rows});
      return response;
    },
    codec: phone.sealer,
  );
  return (phone, service);
}

Future<String> _open(SealedPhone phone, String table, String id,
    String fieldSet) async {
  final row = phone.server.tables[table]![id]!;
  return phone.open(table, row..putIfAbsent('id', () => id), fieldSet,
      asId: id);
}

void main() {
  final forgotten = SealedForgetService.redactorFor('priyanka-rao', ['Priyanka Rao'])!;
  const ids = {'priyanka-rao'};

  test('the preview count comes from the phone and changes nothing', () async {
    final (phone, service) = await _setup();
    final before = jsonEncode(phone.server.tables);
    expect(await service.countPassages(forgotten, entityIds: ids), 3,
        reason: 'two turns and the entry name her; the weather turn does not');
    expect(jsonEncode(phone.server.tables), before);
  });

  test('the preview also counts sealed follow-ups, questions, cards and the '
      'brief, and adds them to the server\'s counts', () async {
    final (phone, service) = await _setup();
    final counts = await service.counts(forgotten, entityIds: ids);
    expect(counts.passages, 3);
    expect(counts.followUps, 1);
    expect(counts.askedQuestions, 1);
    expect(counts.cards, 0);
    expect(counts.brief, isFalse);

    final merged = ForgetPreview.fromJson(const {
      'notebooks': 2, 'followUps': 1, 'askedQuestions': 0, 'cards': 1,
      'briefDeleted': false, 'transcriptPassages': 4,
    }).withSealed(const SealedForgetCounts(
        passages: 3, cards: 2, followUps: 1, askedQuestions: 1, brief: true));
    expect(merged.transcriptPassages, 7);
    expect(merged.cards, 3);
    expect(merged.followUps, 2);
    expect(merged.askedQuestions, 1);
    expect(merged.briefDeleted, isTrue);
    expect(merged.notebooks, 2);
    expect(phone.server.tables['journal_entries'], isNotEmpty);
  });

  test('forget rewrites every sealed row that names her, with "someone"',
      () async {
    final (phone, service) = await _setup();
    final plan = await service.plan(forgotten, entityIds: ids);
    // The follow-up targets her id and the question names her: both are about
    // her, so both are deleted (the server cannot see whom a sealed one targets).
    expect(plan.map((p) => p.kind).toSet(),
        {'turn', 'entry', 'follow_up_delete', 'asked_question', 'state'});
    await service.apply(plan);

    for (final turn in ['t1', 't3']) {
      final text = jsonDecode(
          await _open(phone, 'conversation_turns', turn, 'turn'))['text'] as String;
      expect(text, contains(forgottenStandIn), reason: turn);
      expect(text, isNot(contains('Priyanka')), reason: turn);
    }
    expect(
        jsonDecode(await _open(phone, 'conversation_turns', 't2', 'turn'))['text'],
        _other,
        reason: 'a turn that does not name her is not touched');
    final entryId = phone.server.tables['journal_entries']!.keys.single;
    final entry = jsonDecode(
        await _open(phone, 'journal_entries', entryId, 'entry')) as Map;
    expect(entry['text'], isNot(contains('Priyanka')));
    expect(entry['text'], contains('someone'));
    expect(entry['entityIds'], isNot(contains('priyanka-rao')),
        reason: 'her id leaves the entry\'s links, in the payload');
    expect(phone.server.tables['journal_entries']![entryId]!['entity_ids'],
        isNot(contains('priyanka-rao')),
        reason: 'and in the readable column');

    expect(phone.server.tables['follow_ups'], isEmpty,
        reason: 'a follow-up that targets her is deleted, not just redacted');
    // A question that only names her in its words is redacted, not deleted.
    final askedId = phone.server.tables['asked_questions']!.keys.single;
    final asked = jsonDecode(
        await _open(phone, 'asked_questions', askedId, 'asked_question')) as Map;
    expect(asked['question'], isNot(contains('Priyanka')));
    expect(asked['question'], contains('someone'));
    final state = jsonDecode(
        await _open(phone, 'conversation_state', notebookId, 'state')) as Map;
    expect(state['note'], isNot(contains('Priyanka')));
  });

  test('what goes to the server is ciphertext: the name is nowhere on the wire',
      () async {
    final (phone, service) = await _setup();
    final mark = phone.server.bodies.length;
    await service.run(forgotten, entityIds: ids);
    final sent = phone.server.bodies.skip(mark).join();
    expect(sent, isNot(contains('Priyanka')));
    expect(sent, isNot(contains('someone')));
  });

  test('all or nothing: a refused call leaves every row as it was', () async {
    final (phone, service) = await _setup();
    final before = jsonEncode(phone.server.tables);
    phone.server.failNextRewrite = true;
    await expectLater(service.run(forgotten, entityIds: ids), throwsA(anything));
    expect(jsonEncode(phone.server.tables), before);
  });

  test('a row saved between the read and the write is not overwritten',
      () async {
    final (phone, service) = await _setup();
    final plan = await service.plan(forgotten, entityIds: ids);
    // The user keeps talking: turn t1 is rewritten by someone else.
    final store =
        SupabaseTranscriptStore(phone.server.supabase, sealer: phone.sealer);
    phone.server.tables['conversation_turns']!.remove('t1');
    await store.save(notebookId, _turn('t1', 'something newer, about Priyanka Rao', 1));
    final before = jsonEncode(phone.server.tables);
    await expectLater(service.apply(plan), throwsA(anything));
    expect(jsonEncode(phone.server.tables), before,
        reason: 'the stale row failed the call, so nothing else changed either');
    // Reading again finds the newer text and rewrites it.
    expect(await service.run(forgotten, entityIds: ids), greaterThan(0));
  });

  test('an entry that only links to her (no words) still loses her id',
      () async {
    final (phone, service) = await _setup();
    // An entry whose words do not name her, but whose links do.
    final store = phone.server.tables['journal_entries']!;
    final id = store.keys.single;
    final sealed = await phone.sealer.sealRow(
      notebookId: notebookId,
      table: 'journal_entries',
      rowId: id,
      fieldSet: 'entry',
      payload: {
        'text': 'We talked about the weather.',
        'entityIds': ['priyanka-rao', 'lisbon'],
        'relationIds': ['priyanka-rao__lives_in__lisbon', 'lisbon__near__sintra'],
        'createdAt': '2026-12-18T09:00:00Z',
      },
    );
    store[id]!['payload'] =
        '\\x${sealed.envelope.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';
    final plan = await service.plan(forgotten, entityIds: ids);
    expect(plan.where((p) => p.kind == 'entry'), hasLength(1));
    await service.apply(plan);
    final entry = jsonDecode(await _open(phone, 'journal_entries', id, 'entry')) as Map;
    expect(entry['entityIds'], ['lisbon']);
    expect(entry['relationIds'], ['lisbon__near__sintra']);
    expect(store[id]!['entity_ids'], ['lisbon']);
    expect(store[id]!['relation_ids'], ['lisbon__near__sintra']);
  });

  test('a one-word id never makes a one-word name erasable: "Will Smith" '
      'goes, "I will go" stays', () {
    final redactor =
        SealedForgetService.redactorFor('will', ['Will Smith'])!;
    expect(redactor.redact('I will go and see Will Smith today.'),
        'I will go and see $forgottenStandIn today.');
    expect(redactor.names('I will go'), isFalse);
  });

  test('a one-word name is not erased (R34): no redactor is made', () {
    expect(SealedForgetService.redactorFor('will', ['Will']), isNull);
    expect(SealedForgetService.redactorFor('maya-chen', ['Maya Chen', 'Maya']),
        isNotNull);
  });

  test('a card that names her is rewritten, a brief that names her is deleted',
      () async {
    final (phone, _) = await _setup();
    final sealed = await phone.sealer.sealRow(
      notebookId: notebookId,
      table: 'session_cards',
      rowId: notebookId,
      fieldSet: 'card',
      payload: {'summary': 'Talked about Priyanka Rao and the move.'},
    );
    phone.server.tables['session_cards']![notebookId] = {
      'notebook_id': notebookId,
      'enc_v': 1,
      'key_id': sealed.keyId,
      'payload': '\\x${sealed.envelope.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}',
    };
    var briefHash = 'a' * 64;
    final service = SealedForgetService(
      readRows: (table, columns) async => [
        for (final row in phone.server.tables[table]!.values)
          {'notebook_id': notebookId, ...row}
      ],
      rewrite: (rows) => phone.server.supabase
          .rpc('rewrite_sealed_rows', params: {'p_rows': rows}),
      codec: phone.sealer,
      checkBrief: (f) async => (names: true, hash: briefHash),
    );
    final plan = await service.plan(forgotten, entityIds: ids);
    expect(plan.where((p) => p.kind == 'card'), hasLength(1));
    expect(plan.where((p) => p.kind == 'brief_delete'), hasLength(1));
    expect(byteaFromJson(phone.server.tables['session_cards']![notebookId]!['payload']),
        isNotNull);
  });
}
