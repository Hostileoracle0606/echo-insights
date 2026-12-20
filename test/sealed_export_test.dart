// MVP item 6 (LM-97): the export is decrypted on the phone.
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/logic/merge.dart';
import 'package:lumen/logic/turn_state.dart';
import 'package:lumen/models/graph_patch.dart';
import 'package:lumen/models/entity.dart';
import 'package:lumen/models/journal_state.dart';
import 'package:lumen/services/journal_export_service.dart';
import 'package:lumen/services/notebook_commit_service.dart';
import 'package:lumen/services/sealed_export.dart';
import 'package:lumen/services/transcript_store.dart';

import 'support/sealed_phone.dart';

const _said = 'My sister Priyanka told me she is moving to Lisbon.';

void main() {
  test('sealed turns, entries and the card come back with their words, and a '
      'wrong key fails the export instead of dropping them', () async {
    final phone = await SealedPhone.create();
    await SupabaseTranscriptStore(phone.server.supabase, sealer: phone.sealer)
        .save(
            notebookId,
            ConversationTurn(
              turnId: 't1',
              role: Speaker.user,
              text: _said,
              createdAt: DateTime.utc(2026, 12, 18, 9).toIso8601String(),
              startedAt: DateTime.utc(2026, 12, 18, 9).toIso8601String(),
              input: TurnInput.voice,
            ));
    final merged = merge(
      JournalState.empty(),
      _said,
      const GraphPatch(
        entities: [EntityPatch(name: 'Priyanka', type: EntityType.person)],
        relations: [],
        supersedes: [],
      ),
      readableIds: true,
      followUp: const FollowUpContent(
          question: 'How does she feel?', reason: 'moving', targetEntityIds: []),
      askedQuestion: const AskedQuestionContent(
          question: 'Have you been to Lisbon?', targetEntityIds: []),
    );
    await phone.commit(merged.change);
    final sealedCard = await phone.sealer.sealRow(
      notebookId: notebookId,
      table: 'session_cards',
      rowId: notebookId,
      fieldSet: 'card',
      payload: {'title': 'The move', 'summary': 'Priyanka is leaving.'},
    );
    phone.server.tables['session_cards']![notebookId] = {
      'notebook_id': notebookId,
      'enc_v': 1,
      'payload': '\\x${sealedCard.envelope.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}',
    };
    final entryId = phone.server.tables['journal_entries']!.keys.single;

    // What export_my_data returns for sealed rows: the words are missing.
    Map<String, dynamic> serverChunk() => {
          'version': 1,
          'exportedAt': '2026-12-18T10:00:00Z',
          'notebooks': [
            {
              'id': notebookId,
              'title': 'Untitled',
              'titleSource': 'auto',
              'startedAt': '2026-12-18T09:00:00Z',
              'turns': [
                {'id': 't1', 'speaker': 'user', 'text': '', 'spokenAt': '2026-12-18T09:00:00Z', 'input': 'voice'},
              ],
              'journalEntries': [
                {'id': entryId, 'text': '', 'createdAt': '2026-12-18T09:00:01Z', 'entityIds': ['priyanka'], 'relationIds': []},
              ],
              'card': {},
              'entities': [],
              'relations': [],
              'followUps': [
                {'id': phone.server.tables['follow_ups']!.keys.single, 'question': '', 'reason': '', 'targetEntityIds': [], 'answered': false}
              ],
              'askedQuestions': [
                {'question': '', 'targetEntityIds': [], 'askedAt': '2026-12-18T09:00:02Z'}
              ],
            },
          ],
        };

    SealedExportUnsealer unsealer(PhoneRead read) =>
        SealedExportUnsealer(read: read, codec: phone.sealer);
    Future<List<Map<String, dynamic>>> read(
            String table, String columns, List<String> ids) async =>
        [
          for (final row in phone.server.tables[table]!.values)
            {'notebook_id': notebookId, ...row}
        ];

    final filled = await unsealer(read).unseal(serverChunk());
    final nb = (filled['notebooks'] as List).single as Map;
    expect(((nb['turns'] as List).single as Map)['text'], _said);
    expect(((nb['journalEntries'] as List).single as Map)['text'], _said);
    expect((nb['card'] as Map)['summary'], 'Priyanka is leaving.');
    expect(((nb['followUps'] as List).single as Map)['question'], 'How does she feel?');
    expect(((nb['askedQuestions'] as List).single as Map)['question'], 'Have you been to Lisbon?');
    expect(((nb['journalEntries'] as List).single as Map)['entityIds'], ['priyanka']);

    // Through the real export service.
    final service = JournalExportService(
      rpc: (fn, params) async => serverChunk(),
      listNotebookIds: () async => [notebookId],
      unseal: unsealer(read).unseal,
    );
    final export = await service.fetch();
    expect(export.notebooks.single.turns.single['text'], _said);

    // A row that cannot be opened fails the export.
    final wrong = SealedExportUnsealer(
      read: (table, columns, ids) async => [
        for (final row in await read(table, columns, ids))
          {...row, 'payload': '\\x0102030405'}
      ],
      codec: phone.sealer,
    );
    await expectLater(wrong.unseal(serverChunk()), throwsA(anything));
  });
}

typedef PhoneRead = Future<List<Map<String, dynamic>>> Function(
    String table, String columns, List<String> ids);
