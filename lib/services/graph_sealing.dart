import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../crypto/lumen_crypto.dart';
import '../logic/apply_turn.dart';
import '../models/asked_question.dart';
import '../models/entity.dart';
import '../models/follow_up.dart';
import '../models/journal_entry.dart';
import '../models/journal_state.dart';
import '../models/relation.dart';
import 'card_brief_sealing.dart' show byteaFromJson;
import 'key_errors.dart';
import 'notebook_commit_service.dart';
import 'conversation_state_service.dart' show StateSealer;
import 'sealed_forget_service.dart' show RowCodec;
import 'transcript_store.dart' show TurnSealer;

/// LM-94, trimmed to the MVP (2026-12-18): what the phone seals, and how a
/// notebook is read back.
///
/// **Memory is readable by the server.** The entities and relations a turn
/// merges are committed in the clear (`commit_notebook`'s `applyTurnSealed`
/// kind), so `retrieve-memory`, `embed-entities` and `get_user_graph` keep
/// working. Nothing here seals an entity or a relation any more; the
/// `entityPayload` / `relationPayload` helpers remain only so a ciphertext row
/// written by an earlier build still opens.
///
/// **Conversation text is sealed**: the journal entry, the follow-up, the
/// asked question (in the same commit) and each transcript turn
/// ([sealTurnRow]). The server checks the envelope's shape and size and the
/// notebook's revision; it never decrypts. This file is the phone's half:
/// seal once, keep the ciphertext until the save is answered, read back.
///
/// What each ciphertext is bound to (spec 2.4, [RecordContext]). **Whoever
/// reads these rows later (export, LM-95, LM-97, the migration LM-106) must
/// use the same contexts.** Every row uses the notebook's key.
///
/// | Row | `table` | `rowId` | `fieldSet` | `notebookId` |
/// |---|---|---|---|---|
/// | entry | `journal_entries` | entry id | `entry` | the notebook |
/// | follow-up | `follow_ups` | follow-up id | `follow_up` | the notebook |
/// | asked question | `asked_questions` | question id | `asked_question` | the notebook |
/// | transcript turn | `conversation_turns` | turn id | `turn` | the notebook |
/// | session state | `conversation_state` | notebook id | `state` | the notebook |
///
/// What sits in the clear on the server beside a sealed row: its id, the
/// owner, the notebook, the key id, the envelope's exact size, and the
/// timestamps the RPC keeps (`created_at`, `asked_at`, `spoken_at`).
const entityTable = 'entities';
const relationTable = 'relations';
const entryTable = 'journal_entries';
const followUpTable = 'follow_ups';
const askedQuestionTable = 'asked_questions';
const entityFieldSet = 'entity';
const relationFieldSet = 'relation';
const entryFieldSet = 'entry';
const followUpFieldSet = 'follow_up';
const askedQuestionFieldSet = 'asked_question';

String _iso(DateTime t) => t.toUtc().toIso8601String();

// ── payloads: every text field and every derived field of the row ──────────

Map<String, dynamic> entityPayload(Entity e) => {
      'name': e.name,
      'type': e.type.name,
      'description': e.description,
      'descriptionSource': e.descriptionSource,
      'metadata': e.metadata,
      'mentions': e.mentions,
      'firstSeen': _iso(e.firstSeen),
      'lastSeen': _iso(e.lastSeen),
      'questions': e.questions,
    };

Entity entityFromPayload(String id, Map<String, dynamic> p) => Entity(
      id: id,
      name: p['name'] as String,
      type: EntityType.values.firstWhere(
        (t) => t.name == p['type'],
        orElse: () => EntityType.other,
      ),
      description: p['description'] as String?,
      descriptionSource: (p['descriptionSource'] as String?) ?? 'extracted',
      metadata: (p['metadata'] as Map?)?.cast<String, dynamic>() ?? const {},
      mentions: (p['mentions'] as num?)?.toInt() ?? 1,
      firstSeen: DateTime.parse(p['firstSeen'] as String),
      lastSeen: DateTime.parse(p['lastSeen'] as String),
      questions: (p['questions'] as List?)?.cast<String>(),
    );

Map<String, dynamic> relationPayload(Relation r) => {
      'source': r.source,
      'target': r.target,
      'label': r.label,
      'metadata': r.metadata,
      'createdAt': _iso(r.createdAt),
      'supersededAt': r.supersededAt == null ? null : _iso(r.supersededAt!),
    };

Relation relationFromPayload(String id, Map<String, dynamic> p) => Relation(
      id: id,
      source: p['source'] as String,
      target: p['target'] as String,
      label: p['label'] as String,
      metadata: (p['metadata'] as Map?)?.cast<String, dynamic>() ?? const {},
      createdAt: DateTime.parse(p['createdAt'] as String),
      supersededAt: p['supersededAt'] == null
          ? null
          : DateTime.parse(p['supersededAt'] as String),
    );

Map<String, dynamic> entryPayload(JournalEntry e) => {
      'text': e.text,
      'entityIds': e.entityIds,
      'relationIds': e.relationIds,
      'createdAt': _iso(e.createdAt),
    };

JournalEntry entryFromPayload(String id, Map<String, dynamic> p) => JournalEntry(
      id: id,
      text: p['text'] as String,
      createdAt: DateTime.parse(p['createdAt'] as String),
      entityIds: (p['entityIds'] as List?)?.cast<String>() ?? const [],
      relationIds: (p['relationIds'] as List?)?.cast<String>() ?? const [],
    );

Map<String, dynamic> followUpPayload(FollowUp f) => {
      'question': f.question,
      'reason': f.reason,
      'targetEntityIds': f.targetEntityIds,
      'answered': f.answered,
      'createdAt': _iso(f.createdAt),
    };

FollowUp followUpFromPayload(String id, Map<String, dynamic> p) => FollowUp(
      id: id,
      question: p['question'] as String,
      reason: (p['reason'] as String?) ?? '',
      targetEntityIds: (p['targetEntityIds'] as List?)?.cast<String>() ?? const [],
      createdAt: DateTime.parse(p['createdAt'] as String),
      answered: p['answered'] == true,
    );

Map<String, dynamic> askedQuestionPayload(AskedQuestion q) => {
      'question': q.question,
      'targetEntityIds': q.targetEntityIds,
      'askedAt': _iso(q.askedAt),
    };

AskedQuestion askedQuestionFromPayload(String id, Map<String, dynamic> p) =>
    AskedQuestion(
      id: id,
      question: p['question'] as String,
      targetEntityIds: (p['targetEntityIds'] as List?)?.cast<String>() ?? const [],
      askedAt: DateTime.parse(p['askedAt'] as String),
    );

// ── the pending store ────────────────────────────────────────────────────────

/// Where a sealed change waits for its save to be answered. Holds ciphertext
/// and key ids only (no key, no text).
abstract interface class PendingChangeStore {
  /// Removes every waiting change (sign-out or a different account: they
  /// belong to the account that sealed them).
  Future<void> clear();
  Future<String?> read(String id);
  Future<void> write(String id, String json);
  Future<void> delete(String id);
}

class InMemoryPendingChangeStore implements PendingChangeStore {
  final changes = <String, String>{};

  @override
  Future<void> clear() async => changes.clear();

  @override
  Future<String?> read(String id) async => changes[id];

  @override
  Future<void> write(String id, String json) async => changes[id] = json;

  @override
  Future<void> delete(String id) async => changes.remove(id);
}

/// One small file per pending change under the app's support directory
/// (private to the app, not synced), beside the card and brief records.
class FilePendingChangeStore implements PendingChangeStore {
  FilePendingChangeStore({Future<Directory> Function()? directoryProvider})
      : _directoryProvider =
            directoryProvider ?? getApplicationSupportDirectory;

  final Future<Directory> Function() _directoryProvider;

  Future<File> _file(String id) async {
    final root = await _directoryProvider();
    final safe = id.replaceAll(RegExp(r'[^A-Za-z0-9_.-]'), '_');
    return File('${root.path}/pending_sealed/$safe.json');
  }

  @override
  Future<void> clear() async {
    try {
      final dir = Directory('${(await _directoryProvider()).path}/pending_sealed');
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (error) {
      debugPrint('pending sealed changes not cleared (${error.runtimeType})');
    }
  }

  @override
  Future<String?> read(String id) async {
    final file = await _file(id);
    try {
      return await file.readAsString();
    } on PathNotFoundException {
      // No such file: nothing is waiting. Any OTHER failure is rethrown: "I
      // cannot tell" must never read as "nothing is waiting", or hasPending and
      // sealTurn would disagree about whether bytes are kept.
      return null;
    }
  }

  @override
  Future<void> write(String id, String json) async {
    final file = await _file(id);
    await file.parent.create(recursive: true);
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(json, flush: true);
    await tmp.rename(file.path);
  }

  @override
  Future<void> delete(String id) async {
    try {
      final file = await _file(id);
      if (await file.exists()) await file.delete();
    } catch (error) {
      debugPrint('pending sealed change not removed (${error.runtimeType})');
    }
  }
}

// ── the sealer ───────────────────────────────────────────────────────────────

/// Rows the server cannot hand back as plaintext: reads a table's rows for a
/// notebook (owner-only RLS), every column.
typedef NotebookRowReader = Future<List<Map<String, dynamic>>> Function(
    String table, String notebookId);

/// The notebook's current revision (a plaintext counter).
typedef RevisionReader = Future<int?> Function(String notebookId);

/// Seals a merged turn on the phone and reads a notebook back by opening its
/// rows. The [KeyManager] holds the keys; nothing here sees key bytes.
class GraphSealer
    implements NotebookSealer, TurnSealer, StateSealer, RowCodec {
  GraphSealer({
    required KeyManager keys,
    required Future<KeyId> Function(String notebookId) notebookKey,
    required String? Function() userId,
    required NotebookRowReader rows,
    required RevisionReader revision,
    PendingChangeStore? pending,
  })  : _keys = keys,
        _notebookKey = notebookKey,
        _userId = userId,
        _rows = rows,
        _revision = revision,
        _pending = pending ?? InMemoryPendingChangeStore();

  final KeyManager _keys;
  final Future<KeyId> Function(String notebookId) _notebookKey;
  final String? Function() _userId;
  final NotebookRowReader _rows;
  final RevisionReader _revision;
  final PendingChangeStore _pending;

  static String pendingId(String notebookId, String requestId) =>
      'commit-$notebookId-$requestId';

  Future<String> _user() async {
    final user = _userId();
    if (user == null) throw StateError('A signed-in session is required');
    if (!_keys.isUnlocked || _keys.currentUserId != user) {
      // Throws [KeyManagementException] while the phone has not been unlocked
      // since restart (the caller waits and retries).
      try {
        if (!await _keys.unlock(user)) throw const KeysMissingException();
      } on KeyManagementException catch (e) {
        // A wrapping key that is gone means this phone has no usable key: the
        // phrase is needed, as for no key at all. A phone not yet unlocked
        // since restart has the key and only has to wait.
        if (e.failure == KeyFailure.deviceKeyLost) {
          throw const KeysMissingException();
        }
        if (e.failure == KeyFailure.deviceLocked) {
          throw const KeysLockedException();
        }
        rethrow;
      }
    }
    return user;
  }

  RecordContext _context(
          String user, String notebookId, String table, String id, String set) =>
      RecordContext(
        userId: user,
        notebookId: notebookId,
        table: table,
        rowId: id,
        fieldSet: set,
      );

  Future<String> _seal(KeyId keyId, String user, String notebookId,
      String table, String id, String set, Map<String, dynamic> payload) async {
    final envelope = await _keys.encrypt(
      keyId: keyId,
      plaintext: utf8.encode(jsonEncode(payload)),
      context: _context(user, notebookId, table, id, set),
    );
    return base64Encode(envelope);
  }

  /// [change] sealed for [notebookId], once per [requestId].
  ///
  /// A second call with the same request id returns the first sealed change
  /// byte for byte, whatever [change] now says: a retry after a crash or an
  /// unknown outcome replays identical ciphertext (spec 2.2 and 9), never a
  /// fresh encryption with new nonces. The sealed change is written to the
  /// pending store BEFORE it is returned, so it is on disk before it is sent.
  /// [release] drops it once the save is answered.
  ///
  /// [change] must already have been through `applyTurnChange` (its rules and
  /// checks ran); this seals what it is given.
  @override
  Future<PutEncryptedChange> sealTurn({
    required String notebookId,
    required String requestId,
    required ApplyTurnChange change,
  }) async {
    final id = pendingId(notebookId, requestId);
    final waiting = await _pending.read(id);
    if (waiting != null) {
      return PutEncryptedChange.fromJson(
          (jsonDecode(waiting) as Map).cast<String, dynamic>());
    }
    final entryId = change.entryId;
    final at = change.createdAt;
    if (entryId == null || at == null) {
      throw const InvalidChange('the change has not been through the merge');
    }
    final user = await _user();
    final keyId = await _notebookKey(notebookId);
    final key = keyId.toString();

    final entry = JournalEntry(
      id: entryId,
      text: change.entryText,
      createdAt: at,
      entityIds: change.entryEntityIds,
      relationIds: change.entryRelationIds,
    );
    // MVP (2026-12-18): memory stays readable by the server so retrieval and
    // get_user_graph keep working. Only conversation text is sealed: the
    // journal entry, the follow-up and the asked question. The entities and
    // relations go in the clear, exactly as ApplyTurnChange sends them.
    final readable = change.toJson();
    final out = <String, dynamic>{
      'kind': 'applyTurnSealed',
      'entry': {
        'id': entryId,
        'keyId': key,
        'payload': await _seal(keyId, user, notebookId, entryTable, entryId,
            entryFieldSet, entryPayload(entry)),
        'createdAt': _iso(at),
        // The graph is readable by design, so the entry's links to it are too
        // (get_entity_mentions: when and in which session an entity came up).
        // The words stay inside the payload.
        'entityIds': change.entryEntityIds,
        'relationIds': change.entryRelationIds,
        // An id, not text: deleting this entry erases that turn's Mem0
        // memories (they are tagged with the turn id).
        if (change.turnId != null) 'turnId': change.turnId,
      },
      'entities': readable['entities'],
      'relations': readable['relations'],
      if (change.followUp != null)
        'followUps': [
          {
            'id': change.followUpId!,
            'keyId': key,
            'payload': await _seal(
                keyId,
                user,
                notebookId,
                followUpTable,
                change.followUpId!,
                followUpFieldSet,
                followUpPayload(FollowUp(
                  id: change.followUpId!,
                  question: change.followUp!.question,
                  reason: change.followUp!.reason,
                  targetEntityIds: change.followUp!.targetEntityIds,
                  createdAt: at,
                  answered: false,
                ))),
            'createdAt': _iso(at),
          },
        ],
      if (change.askedQuestion != null)
        'askedQuestions': [
          {
            'id': change.askedQuestionId!,
            'keyId': key,
            'payload': await _seal(
                keyId,
                user,
                notebookId,
                askedQuestionTable,
                change.askedQuestionId!,
                askedQuestionFieldSet,
                askedQuestionPayload(AskedQuestion(
                  id: change.askedQuestionId!,
                  question: change.askedQuestion!.question,
                  targetEntityIds: change.askedQuestion!.targetEntityIds,
                  askedAt: at,
                ))),
            'askedAt': _iso(at),
          },
        ],
      if (change.deleteAskedQuestionIds.isNotEmpty)
        'deleteAskedQuestionIds': change.deleteAskedQuestionIds,
    };
    final sealed = PutEncryptedChange(out);
    await _pending.write(id, jsonEncode(sealed.toJson()));
    return sealed;
  }

  /// MVP: a conversation turn's words, sealed under the notebook key. Bound to
  /// table `conversation_turns`, row id = the turn id, field set `turn`.
  /// Returns the columns to store beside the plain `speaker`, `spoken_at` and
  /// `input`: the key id and the envelope as `\x` hex.
  @override
  Future<Map<String, dynamic>> sealTurnRow({
    required String notebookId,
    required String turnId,
    required Map<String, dynamic> payload,
  }) async {
    final user = await _user();
    final keyId = await _notebookKey(notebookId);
    final envelope = await _keys.encrypt(
      keyId: keyId,
      plaintext: utf8.encode(jsonEncode(payload)),
      context: _context(user, notebookId, 'conversation_turns', turnId, 'turn'),
    );
    return {
      'enc_v': 1,
      'key_id': keyId.toString(),
      'payload':
          '\\x${envelope.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}',
    };
  }

  /// The session state record, sealed under the notebook key (table
  /// `conversation_state`, row id = the notebook id, field set `state`).
  @override
  Future<({String keyId, List<int> envelope})> sealState(
      String notebookId, Map<String, dynamic> state) async {
    final user = await _user();
    final keyId = await _notebookKey(notebookId);
    final envelope = await _keys.encrypt(
      keyId: keyId,
      plaintext: utf8.encode(jsonEncode(state)),
      context:
          _context(user, notebookId, 'conversation_state', notebookId, 'state'),
    );
    return (keyId: keyId.toString(), envelope: envelope);
  }

  @override
  Future<Map<String, dynamic>> openState(
      String notebookId, List<int> envelope) async {
    final user = await _user();
    await _notebookKey(notebookId);
    final clear = await _keys.decrypt(
      envelope: envelope,
      context:
          _context(user, notebookId, 'conversation_state', notebookId, 'state'),
    );
    return (jsonDecode(utf8.decode(clear)) as Map).cast<String, dynamic>();
  }

  /// Any sealed row, opened with the context its writer used (the forget).
  @override
  Future<Map<String, dynamic>> openRow({
    required String notebookId,
    required String table,
    required String rowId,
    required String fieldSet,
    required List<int> envelope,
  }) async {
    final user = await _user();
    await _notebookKey(notebookId);
    final clear = await _keys.decrypt(
      envelope: envelope,
      context: _context(user, notebookId, table, rowId, fieldSet),
    );
    return (jsonDecode(utf8.decode(clear)) as Map).cast<String, dynamic>();
  }

  /// [payload] sealed again for the same row (a fresh nonce).
  @override
  Future<({String keyId, List<int> envelope})> sealRow({
    required String notebookId,
    required String table,
    required String rowId,
    required String fieldSet,
    required Map<String, dynamic> payload,
  }) async {
    final user = await _user();
    final keyId = await _notebookKey(notebookId);
    final envelope = await _keys.encrypt(
      keyId: keyId,
      plaintext: utf8.encode(jsonEncode(payload)),
      context: _context(user, notebookId, table, rowId, fieldSet),
    );
    return (keyId: keyId.toString(), envelope: envelope);
  }

  @override
  Future<Map<String, dynamic>> openTurnRow(
      String notebookId, Map<String, dynamic> row) async {
    final user = await _user();
    await _notebookKey(notebookId);
    final payload = byteaFromJson(row['payload']);
    if (payload == null) throw const FormatException('A stored turn has no ciphertext');
    final clear = await _keys.decrypt(
      envelope: payload,
      context: _context(
          user, notebookId, 'conversation_turns', '${row['turn_id']}', 'turn'),
    );
    return (jsonDecode(utf8.decode(clear)) as Map).cast<String, dynamic>();
  }

  /// Whether the commit sent under [requestId] for [notebookId] has not been
  /// answered yet (its sealed bytes are still kept). A retry of it replays
  /// those exact bytes.
  Future<bool> hasPending(String notebookId, String requestId) async =>
      await _pending.read(pendingId(notebookId, requestId)) != null;

  /// Drops every waiting sealed change (sign-out or an account change).
  Future<void> clearPending() => _pending.clear();

  @override
  Future<void> release(String notebookId, String requestId) =>
      _pending.delete(pendingId(notebookId, requestId));

  // ── reading ────────────────────────────────────────────────────────────────

  Future<Map<String, dynamic>> _decrypt(String user, String notebookId,
      String table, String set, Map<String, dynamic> row) async {
    final payload = byteaFromJson(row['payload']);
    if (payload == null) {
      throw const FormatException('A stored row has no ciphertext');
    }
    final clear = await _keys.decrypt(
      envelope: payload,
      context: _context(user, notebookId, table, '${row['id']}', set),
    );
    final decoded = jsonDecode(utf8.decode(clear));
    if (decoded is! Map) throw const FormatException('A stored row is not a row');
    return decoded.cast<String, dynamic>();
  }

  /// Every row of [table] for [notebookId], opened: a ciphertext row is
  /// decrypted, a legacy plaintext row (`enc_v` 0, an account that has not
  /// migrated yet, LM-106) is read from its columns with [fromColumns].
  Future<List<T>> _read<T>(
    String table,
    String set,
    String notebookId,
    T Function(String id, Map<String, dynamic> payload) fromPayload,
    Map<String, dynamic> Function(Map<String, dynamic> row) fromColumns,
  ) async {
    final rows = await _rows(table, notebookId);
    final out = <T>[];
    String? user;
    for (final row in rows) {
      if (row['enc_v'] == 1) {
        user ??= await _user();
        // Loads the notebook key into the manager.
        await _notebookKey(notebookId);
        out.add(fromPayload('${row['id']}',
            await _decrypt(user, notebookId, table, set, row)));
      } else {
        out.add(fromPayload('${row['id']}', fromColumns(row)));
      }
    }
    return out;
  }

  /// The notebook's rows and revision, opened. Null when the notebook is not
  /// found (not the caller's, or no such id).
  @override
  Future<NotebookSnapshot?> readSnapshot(String notebookId) async {
    final revision = await _revision(notebookId);
    if (revision == null) return null;
    // A list, not a record: a record's .wait wraps the first error in a
    // ParallelWaitError, and callers need to see KeysMissingException itself.
    final results = await Future.wait<Object>([
      _read(entityTable, entityFieldSet, notebookId, entityFromPayload,
          _entityColumns),
      _read(relationTable, relationFieldSet, notebookId, relationFromPayload,
          _relationColumns),
      _read(entryTable, entryFieldSet, notebookId, entryFromPayload,
          _entryColumns),
      _read(followUpTable, followUpFieldSet, notebookId, followUpFromPayload,
          _followUpColumns),
      _read(askedQuestionTable, askedQuestionFieldSet, notebookId,
          askedQuestionFromPayload, _askedColumns),
    ]);
    final entities = results[0] as List<Entity>;
    final relations = results[1] as List<Relation>;
    final entries = results[2] as List<JournalEntry>;
    final followUps = results[3] as List<FollowUp>;
    final asked = results[4] as List<AskedQuestion>;
    entries.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    followUps.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    asked.sort((a, b) => b.askedAt.compareTo(a.askedAt));
    return NotebookSnapshot(
      notebookId: notebookId,
      revision: revision,
      state: JournalState(
        entries: entries,
        entities: {for (final e in entities) e.id: e},
        relations: {for (final r in relations) r.id: r},
        followUps: followUps,
      ),
      askedQuestions: asked.take(maxAskedQuestions).toList(),
    );
  }
}

// ── legacy plaintext rows, as the columns hold them ─────────────────────────

Map<String, dynamic> _entityColumns(Map<String, dynamic> r) => {
      'name': r['name'],
      'type': r['type'],
      'description': r['description'],
      'descriptionSource': r['description_source'],
      'metadata': r['metadata'],
      'mentions': r['mentions'],
      'firstSeen': r['first_seen'],
      'lastSeen': r['last_seen'],
      'questions': r['questions'],
    };

Map<String, dynamic> _relationColumns(Map<String, dynamic> r) => {
      'source': r['source_id'],
      'target': r['target_id'],
      'label': r['label'],
      'metadata': r['metadata'],
      'createdAt': r['created_at'],
      'supersededAt': r['superseded_at'],
    };

Map<String, dynamic> _entryColumns(Map<String, dynamic> r) => {
      'text': r['text'],
      'entityIds': r['entity_ids'],
      'relationIds': r['relation_ids'],
      'createdAt': r['created_at'],
    };

Map<String, dynamic> _followUpColumns(Map<String, dynamic> r) => {
      'question': r['question'],
      'reason': r['reason'],
      'targetEntityIds': r['target_entity_ids'],
      'answered': r['answered'],
      'createdAt': r['created_at'],
    };

Map<String, dynamic> _askedColumns(Map<String, dynamic> r) => {
      'question': r['question'],
      'targetEntityIds': r['target_entity_ids'],
      'askedAt': r['asked_at'],
    };
