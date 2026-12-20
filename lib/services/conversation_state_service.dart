import 'package:supabase_flutter/supabase_flutter.dart';

import 'card_brief_sealing.dart' show byteaFromJson, byteaLiteral;

/// The phone's half of the sealed session state (MVP 2026-12-18): the state
/// is conversation text, so it is sealed on the phone. Implemented by
/// `GraphSealer`.
abstract interface class StateSealer {
  /// The envelope for [state] under the notebook key and the key's id.
  Future<({String keyId, List<int> envelope})> sealState(
      String notebookId, Map<String, dynamic> state);

  Future<Map<String, dynamic>> openState(
      String notebookId, List<int> envelope);
}

/// EC-04: the session state record of one conversation (conversation_state).
/// Saved after each finalized turn on the record, read when a conversation
/// is reopened, deleted when it ends.
///
/// With a [sealer] the state is stored as ciphertext
/// (`save_conversation_state_enc`) and opened on the phone; without one (tests,
/// an account that has no keys yet) the plaintext RPCs are used as before, and
/// an encrypted account's server refuses them.
class ConversationStateService {
  ConversationStateService(this._client, {StateSealer? sealer})
      : _sealer = sealer;
  final SupabaseClient _client;
  final StateSealer? _sealer;

  Future<void> save(String notebookId, Map<String, dynamic> state) async {
    final sealer = _sealer;
    if (sealer == null) {
      await _client.rpc('save_conversation_state', params: {
        'p_notebook_id': notebookId,
        'p_state': state,
      });
      return;
    }
    final sealed = await sealer.sealState(notebookId, state);
    await _client.rpc('save_conversation_state_enc', params: {
      'p_notebook_id': notebookId,
      'p_key_id': sealed.keyId,
      'p_payload': byteaLiteral(sealed.envelope),
    });
  }

  Future<Map<String, dynamic>?> load(String notebookId) async {
    final sealer = _sealer;
    if (sealer == null) {
      final data = await _client.rpc('get_conversation_state', params: {
        'p_notebook_id': notebookId,
      });
      return data is Map<String, dynamic> ? data : null;
    }
    final row = await _client
        .from('conversation_state')
        .select('enc_v, state, payload')
        .eq('notebook_id', notebookId)
        .maybeSingle();
    if (row == null) return null;
    if (row['enc_v'] != 1) {
      final state = row['state'];
      return state is Map ? state.cast<String, dynamic>() : null;
    }
    final payload = byteaFromJson(row['payload']);
    if (payload == null) return null;
    return sealer.openState(notebookId, payload);
  }

  Future<void> clear(String notebookId) =>
      _client.rpc('clear_conversation_state', params: {
        'p_notebook_id': notebookId,
      });
}
