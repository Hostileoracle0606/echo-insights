import 'dart:convert';

import 'package:lumen/crypto/lumen_crypto.dart';
import 'package:lumen/services/card_brief_sealing.dart' show byteaFromJson;
import 'package:lumen/services/graph_sealing.dart';
import 'package:lumen/services/notebook_commit_service.dart';

import 'fake_cipher_server.dart';

const notebookId = '8e03b8f4-4f20-4df3-8398-d854adc32b14';
const userId = 'user-1';

/// A phone for the ciphertext path (LM-94): real key logic over a fake key
/// manager, a graph sealer, a commit service, and a fake ciphertext store.
class SealedPhone {
  SealedPhone(this.keys, this.server, this.pending, this.sealer, this.service,
      this.notebookKeys);

  final FakeKeyManager keys;
  final FakeCipherServer server;
  final InMemoryPendingChangeStore pending;
  final GraphSealer sealer;
  final NotebookCommitService service;
  final Map<String, KeyId> notebookKeys;

  static Future<SealedPhone> create({FakeCipherServer? server}) async {
    final keys = FakeKeyManager();
    await keys.createAccountKeys(userId);
    final fake = server ?? FakeCipherServer();
    final pending = InMemoryPendingChangeStore();
    final notebookKeys = <String, KeyId>{};
    final sealer = GraphSealer(
      keys: keys,
      notebookKey: (id) async {
        final known = notebookKeys[id];
        if (known != null) return known;
        final created = await keys.createNotebookKey(notebookId: id);
        return notebookKeys[id] = created.keyId;
      },
      userId: () => userId,
      rows: fake.rows,
      revision: (_) async => fake.revision,
      pending: pending,
    );
    return SealedPhone(keys, fake, pending, sealer,
        NotebookCommitService(fake.supabase, sealer: sealer), notebookKeys);
  }

  Future<CommitOutcome> commit(
    ApplyTurnChange change, {
    int? expectedRevision,
    String requestId = 'request-1',
  }) =>
      service.commitNotebook(
        notebookId: notebookId,
        expectedRevision: expectedRevision ?? server.revision,
        requestId: requestId,
        change: change,
      );

  Future<String> open(String table, Map<String, dynamic> row, String set,
      {String? asId}) async {
    final clear = await keys.decrypt(
      envelope: byteaFromJson(row['payload'])!,
      context: RecordContext(
        userId: userId,
        notebookId: notebookId,
        table: table,
        rowId: asId ?? row['id'] as String,
        fieldSet: set,
      ),
    );
    return utf8.decode(clear);
  }
}

