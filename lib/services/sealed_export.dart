import 'card_brief_sealing.dart' show byteaFromJson;
import 'sealed_forget_service.dart' show RowCodec;

/// Reads the sealed (`enc_v` 1) rows of [table] for [notebookIds], with
/// [columns]. RLS keeps it to the caller's own.
typedef SealedNotebookRows = Future<List<Map<String, dynamic>>> Function(
    String table, String columns, List<String> notebookIds);

/// Export my journal (LM-97), decrypted on the phone.
///
/// `export_my_data` returns a sealed turn, entry or card with its words
/// missing (the server holds none): an empty `text`, an empty card. This puts
/// the words back, from the ciphertext rows, opened here with the notebook's
/// key. Nothing leaves the phone but the zip the user shares.
class SealedExportUnsealer {
  SealedExportUnsealer({required SealedNotebookRows read, required RowCodec codec})
      : _read = read,
        _codec = codec;

  final SealedNotebookRows _read;
  final RowCodec _codec;

  /// [chunk]: one `export_my_data` answer. Returns it with sealed words filled
  /// in. A row that cannot be opened (a wrong or missing key) throws: an
  /// export must never quietly drop what the user asked for.
  Future<Map<String, dynamic>> unseal(Map<String, dynamic> chunk) async {
    final notebooks = (chunk['notebooks'] as List? ?? const [])
        .cast<Map<String, dynamic>>();
    if (notebooks.isEmpty) return chunk;
    final ids = [for (final n in notebooks) n['id'] as String];

    Future<Map<String, Map<String, dynamic>>> opened({
      required String table,
      required String columns,
      required String id,
      required String fieldSet,
    }) async {
      final out = <String, Map<String, dynamic>>{};
      for (final row in await _read(table, columns, ids)) {
        final envelope = byteaFromJson(row['payload']);
        final nb = row['notebook_id'] as String?;
        if (envelope == null || nb == null) continue;
        final rowId = row[id] as String? ?? nb;
        out['$nb/$rowId'] = await _codec.openRow(
          notebookId: nb,
          table: table,
          rowId: rowId,
          fieldSet: fieldSet,
          envelope: envelope,
        );
      }
      return out;
    }

    final turns = await opened(
        table: 'conversation_turns',
        columns: 'notebook_id, turn_id, payload',
        id: 'turn_id',
        fieldSet: 'turn');
    final entries = await opened(
        table: 'journal_entries',
        columns: 'id, notebook_id, payload',
        id: 'id',
        fieldSet: 'entry');
    final cards = await opened(
        table: 'session_cards',
        columns: 'notebook_id, payload',
        id: 'notebook_id',
        fieldSet: 'card');

    final followUps = await opened(
        table: 'follow_ups',
        columns: 'id, notebook_id, payload',
        id: 'id',
        fieldSet: 'follow_up');
    final asked = await opened(
        table: 'asked_questions',
        columns: 'id, notebook_id, payload',
        id: 'id',
        fieldSet: 'asked_question');
    final states = await opened(
        table: 'conversation_state',
        columns: 'notebook_id, payload',
        id: 'notebook_id',
        fieldSet: 'state');

    // Rows the server exported with the question missing are sealed ones:
    // dropped here, and rebuilt below from what the phone opened.
    bool sealed(Object? row) =>
        row is Map && (row['question'] as String? ?? '').isEmpty;

    return {
      ...chunk,
      'notebooks': [
        for (final n in notebooks)
          {
            ...n,
            'turns': [
              for (final t in (n['turns'] as List? ?? const []))
                _fill(t as Map<String, dynamic>, turns['${n['id']}/${t['id']}']),
            ],
            'journalEntries': [
              for (final e in (n['journalEntries'] as List? ?? const []))
                _fill(e as Map<String, dynamic>,
                    entries['${n['id']}/${e['id']}']),
            ],
            if (cards['${n['id']}/${n['id']}'] != null)
              'card': cards['${n['id']}/${n['id']}'],
            'followUps': [
              for (final f in (n['followUps'] as List? ?? const []))
                if (!sealed(f)) f,
              for (final e in followUps.entries)
                if (e.key.startsWith('${n['id']}/')) {'id': e.key.split('/').last, ...e.value},
            ],
            'askedQuestions': [
              for (final a in (n['askedQuestions'] as List? ?? const []))
                if (!sealed(a)) a,
              for (final e in asked.entries)
                if (e.key.startsWith('${n['id']}/')) e.value,
            ],
            if (states['${n['id']}/${n['id']}'] != null)
              'sessionState': states['${n['id']}/${n['id']}'],
          },
      ],
    };
  }

  static Map<String, dynamic> _fill(
          Map<String, dynamic> row, Map<String, dynamic>? payload) =>
      payload == null ? row : {...row, 'text': payload['text'] ?? row['text']};
}
