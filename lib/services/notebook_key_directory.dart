import 'dart:typed_data';

import '../crypto/lumen_crypto.dart';
import 'card_brief_sealing.dart';

/// Reads a notebook's wrapped keys (`wrapped_keys`, owner-only RLS): rows with
/// `key_id`, `purpose`, `notebook_id`, `wrapped` (bytea), `mk_version`,
/// `retired_at`.
typedef WrappedKeyReader = Future<List<Map<String, dynamic>>> Function(
    String notebookId);

/// Calls a Supabase RPC with the user's token.
typedef KeyRpc = Future<Object?> Function(String fn,
    [Map<String, dynamic>? params]);

/// Finds, or makes and registers, the key that seals a notebook (LM-93).
///
/// A notebook's key is created on the phone, wrapped under the master key and
/// uploaded as ciphertext with `put_wrapped_key`; the server never holds it in
/// the clear. A second phone fetches the wrapped key and unwraps it with
/// [KeyManager.loadWrappedKey].
///
/// Also registers the user-data key (the one the brief is sealed under). That
/// key is derived from the master key, so there is nothing to wrap: the server
/// only needs a row that names its id (`save_session_brief_enc` checks the
/// caller owns an un-retired `user_data` key with that id), and the one-byte
/// `wrapped` value is a placeholder the server never reads.
class NotebookKeyDirectory {
  NotebookKeyDirectory({
    required KeyManager keys,
    required WrappedKeyReader readKeys,
    required KeyRpc rpc,
  })  : _keys = keys,
        _readKeys = readKeys,
        _rpc = rpc;

  final KeyManager _keys;
  final WrappedKeyReader _readKeys;
  final KeyRpc _rpc;

  final _loaded = <String, KeyId>{};
  final _inFlight = <String, Future<KeyId>>{};

  /// Forgets every notebook key found so far (sign-out or a different account:
  /// the key manager is locked at the same time, so nothing stale is reused).
  void clear() {
    _loaded.clear();
    _inFlight.clear();
  }

  /// How many notebook keys are remembered (tests).
  int get cachedCount => _loaded.length;

  /// The key that seals [notebookId]'s card, loaded into the manager.
  Future<KeyId> notebookKey(String notebookId) {
    final known = _loaded[notebookId];
    if (known != null) return Future.value(known);
    return _inFlight[notebookId] ??= _find(notebookId).whenComplete(() {
      // A block body: returning the removed future would make this wait on
      // itself.
      _inFlight.remove(notebookId);
    });
  }

  Future<KeyId> _find(String notebookId) async {
    final rows = await _readKeys(notebookId);
    for (final row in rows) {
      if (row['purpose'] != 'notebook' || row['retired_at'] != null) continue;
      final wrapped = byteaFromJson(row['wrapped']);
      final id = row['key_id'];
      final version = row['mk_version'];
      if (wrapped == null || id is! String || version is! int) continue;
      final key = WrappedKey(
        keyId: KeyId.parse(id),
        purpose: KeyPurpose.notebook,
        notebookId: notebookId,
        wrapped: wrapped,
        mkVersion: version,
      );
      await _keys.loadWrappedKey(key);
      return _loaded[notebookId] = key.keyId;
    }
    final created = await _keys.createNotebookKey(notebookId: notebookId);
    await _register(created);
    return _loaded[notebookId] = created.keyId;
  }

  Future<void> _register(WrappedKey key) async {
    final result = await _rpc('put_wrapped_key', {
      'p_key_id': key.keyId.toString(),
      'p_purpose': 'notebook',
      'p_notebook_id': key.notebookId,
      'p_wrapped': byteaLiteral(key.wrapped),
      'p_mk_version': key.mkVersion,
    });
    if (result is Map && result['status'] == 'saved') return;
    throw const FormatException('Invalid put_wrapped_key response');
  }

  /// Tells the server the user-data key's id (see the class comment).
  Future<void> registerUserDataKey() async {
    final result = await _rpc('put_wrapped_key', {
      'p_key_id': _keys.userDataKeyId.toString(),
      'p_purpose': 'user_data',
      'p_notebook_id': null,
      'p_wrapped': byteaLiteral(Uint8List.fromList(const [1])),
      'p_mk_version': 1,
    });
    if (result is Map && result['status'] == 'saved') return;
    throw const FormatException('Invalid put_wrapped_key response');
  }
}
