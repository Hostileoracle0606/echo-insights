import 'package:supabase_flutter/supabase_flutter.dart';

import '../logic/turn_state.dart';

/// A notebook's conversation on the server (`conversation_turns`), so it
/// survives reinstalls and shows on every device (plan: Phase 3).
abstract interface class TranscriptStore {
  /// The notebook's most recent turns, oldest first.
  Future<List<ConversationTurn>> load(String notebookId, {int limit = 500});

  /// Saves one finalized turn. Idempotent: a retry of a saved turn is a
  /// no-op.
  Future<void> save(String notebookId, ConversationTurn turn);
}

/// The phone's half of the sealed transcript (MVP 2026-12-18): a turn's words
/// are sealed on the phone and the server stores ciphertext only. Implemented
/// by `GraphSealer`.
abstract interface class TurnSealer {
  /// The columns that replace `text`: `enc_v`, `key_id`, `payload`.
  Future<Map<String, dynamic>> sealTurnRow({
    required String notebookId,
    required String turnId,
    required Map<String, dynamic> payload,
  });

  /// The `{text, contextText}` a ciphertext `conversation_turns` row holds.
  Future<Map<String, dynamic>> openTurnRow(
      String notebookId, Map<String, dynamic> row);
}

class SupabaseTranscriptStore implements TranscriptStore {
  /// With [sealer] the words are stored as ciphertext. Without one (tests) the
  /// plaintext row is written, as before Phase 3.
  SupabaseTranscriptStore(this._client, {TurnSealer? sealer}) : _sealer = sealer;

  final SupabaseClient _client;
  final TurnSealer? _sealer;
  static const _table = 'conversation_turns';

  @override
  Future<List<ConversationTurn>> load(
    String notebookId, {
    int limit = 500,
  }) async {
    final rows = await _client
        .from(_table)
        .select(
            'turn_id, speaker, text, spoken_at, input, context_text, enc_v, payload')
        .eq('notebook_id', notebookId)
        .order('spoken_at', ascending: false)
        .limit(limit);
    return [
      for (final row in rows.reversed)
        turnFromRow(await openTurnIfSealed(_sealer, notebookId, row)),
    ];
  }

  @override
  Future<void> save(String notebookId, ConversationTurn turn) async {
    final row = turnToRow(notebookId, turn);
    final sealer = _sealer;
    if (sealer != null) {
      row
        ..['text'] = ''
        ..addAll(await sealer.sealTurnRow(
          notebookId: notebookId,
          turnId: turn.turnId,
          payload: {'text': turn.text, 'contextText': null},
        ));
    }
    await _client.from(_table).upsert(
          row,
          onConflict: 'notebook_id,turn_id',
          ignoreDuplicates: true,
        );
  }
}

/// [row] with its words in place: a ciphertext row (`enc_v` 1) is opened by
/// [sealer], a plaintext row is returned as it is.
Future<Map<String, dynamic>> openTurnIfSealed(
    TurnSealer? sealer, String notebookId, Map<String, dynamic> row) async {
  if (row['enc_v'] != 1) return row;
  if (sealer == null) {
    throw StateError('A sealed turn needs the phone\'s key to be read');
  }
  final opened = await sealer.openTurnRow(notebookId, row);
  return {
    ...row,
    'text': opened['text'],
    'context_text': opened['contextText'] ?? row['context_text'],
  };
}

/// The row for [turn]; `user_id` defaults to the caller on the server.
Map<String, dynamic> turnToRow(String notebookId, ConversationTurn turn) => {
      'notebook_id': notebookId,
      'turn_id': turn.turnId,
      'speaker': turn.role == Speaker.user ? 'user' : 'assistant',
      'text': turn.text,
      'spoken_at': DateTime.parse(turn.startedAt).toUtc().toIso8601String(),
      'input': turn.input.name,
    };

ConversationTurn turnFromRow(Map<String, dynamic> row) {
  final spokenAt =
      DateTime.parse(row['spoken_at'] as String).toUtc().toIso8601String();
  return ConversationTurn(
    turnId: row['turn_id'] as String,
    role: row['speaker'] == 'user' ? Speaker.user : Speaker.assistant,
    text: row['text'] as String,
    createdAt: spokenAt,
    startedAt: spokenAt,
    input: TurnInput.parse(row['input']),
    contextText: row['context_text'] as String?,
  );
}
