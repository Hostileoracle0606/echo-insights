import 'dart:convert';
import 'dart:typed_data';

import 'package:lumen/crypto/lumen_crypto.dart';
import 'package:lumen/services/card_brief_sealing.dart';

/// A sealer over the real key logic with a small, fast KDF (FakeKeyManager):
/// one user, the account keys created, notebook keys made on first use.
class TestSealer {
  TestSealer._(this.keys, this.pending, this.sealer, this.notebookKeys);

  static const userId = 'user-1';

  /// The phone's key manager, unlocked for [userId].
  final FakeKeyManager keys;

  /// What waits for a save to be answered (ciphertext only).
  final InMemoryPendingSealedStore pending;
  final CardBriefSealer sealer;

  /// Notebook id -> the key made for it.
  final Map<String, KeyId> notebookKeys;

  /// A sealer for a service that never seals in the test (nobody signed in,
  /// or it only reads): it has no keys, and any use throws.
  static CardBriefSealer unused() => CardBriefSealer(
        keys: FakeKeyManager(),
        notebookKey: (_) async => throw StateError('no keys in this test'),
        userId: () => null,
      );

  static Future<TestSealer> create({
    FakeKeyManager? keys,
    InMemoryPendingSealedStore? pending,
  }) async {
    final manager = keys ?? FakeKeyManager();
    if (!manager.isUnlocked) await manager.createAccountKeys(userId);
    final store = pending ?? InMemoryPendingSealedStore();
    final notebookKeys = <String, KeyId>{};
    final sealer = CardBriefSealer(
      keys: manager,
      notebookKey: (notebookId) async {
        final known = notebookKeys[notebookId];
        if (known != null) return known;
        final created = await manager.createNotebookKey(notebookId: notebookId);
        return notebookKeys[notebookId] = created.keyId;
      },
      userId: () => userId,
      pending: store,
    );
    return TestSealer._(manager, store, sealer, notebookKeys);
  }

  /// The card inside a `save_session_card_enc` call's arguments, opened with
  /// this phone's keys (what only the device can do).
  Future<Map<String, dynamic>> openSavedCard(
      Map<String, dynamic> params) async {
    final clear = await keys.decrypt(
      envelope: byteaFromJson(params['p_payload'])!,
      context: RecordContext(
        userId: userId,
        notebookId: params['p_notebook_id'] as String,
        table: cardTable,
        rowId: params['p_notebook_id'] as String,
        fieldSet: cardFieldSet,
      ),
    );
    return (jsonDecode(utf8.decode(clear)) as Map).cast<String, dynamic>();
  }

  /// The brief inside a `save_session_brief_enc` call's arguments.
  Future<Map<String, dynamic>> openSavedBrief(
      Map<String, dynamic> params) async {
    final clear = await keys.decrypt(
      envelope: byteaFromJson(params['p_payload'])!,
      context: const RecordContext(
        userId: userId,
        table: briefTable,
        rowId: userId,
        fieldSet: briefFieldSet,
      ),
    );
    return (jsonDecode(utf8.decode(clear)) as Map).cast<String, dynamic>();
  }

  /// The brief's audio inside a `save_session_brief_enc` call, or null.
  Future<Uint8List?> openSavedAudio(Map<String, dynamic> params) async {
    final sealed = byteaFromJson(params['p_audio']);
    if (sealed == null) return null;
    return keys.decrypt(
      envelope: sealed,
      context: const RecordContext(
        userId: userId,
        table: briefTable,
        rowId: userId,
        fieldSet: briefAudioFieldSet,
      ),
    );
  }
}
