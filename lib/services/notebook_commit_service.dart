import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../logic/apply_turn.dart' show InvalidChange;
import '../models/asked_question.dart';
import '../models/entity.dart';
import '../models/follow_up.dart';
import '../models/journal_entry.dart';
import '../models/journal_state.dart';
import '../models/relation.dart';

/// The one write seam for a notebook's journal/graph data. PostgreSQL owns
/// ownership, write order, UUID generation, atomicity, and retry safety —
/// this service is a thin adapter over the `commit_notebook` /
/// `get_notebook_snapshot` RPCs (see
/// supabase/migrations/20260821000000_notebook_commit_module.sql). Mirrors
/// src/lib/notebook-commit.ts on the web side: same wire contract, same two
/// entry points, so both clients are adapters over one server-owned module.
class NotebookCommitService {
  final SupabaseClient _client;
  final NotebookSealer? _sealer;

  /// [sealer] is the phone's half of the ciphertext path (LM-94): with it, an
  /// [ApplyTurnChange] is sealed on the phone and sent as a [PutEncryptedChange]
  /// (the server holds no plaintext graph), and a snapshot is read by opening
  /// the notebook's rows. Without one (tests, an account that is not
  /// encrypted yet) the plaintext RPCs are used as before.
  const NotebookCommitService(this._client, {NotebookSealer? sealer})
      : _sealer = sealer;

  /// One requestId per logical write; keep the SAME id across retries.
  static String newRequestId() => const Uuid().v4();

  Future<CommitOutcome> commitNotebook({
    required String notebookId,
    required int expectedRevision,
    required String requestId,
    required NotebookChange change,
  }) async {
    final sealer = _sealer;
    final seals = sealer != null && change is ApplyTurnChange;
    Map<String, dynamic> wire;
    if (seals) {
      try {
        // Sealed once per request id and kept on disk until answered, so a
        // retry sends identical bytes.
        wire = (await sealer.sealTurn(
          notebookId: notebookId,
          requestId: requestId,
          change: change,
        ))
            .toJson();
      } on InvalidChange {
        // What the server's own check used to refuse: nothing is sent.
        return const CommitRejected(code: 'invalidChange');
      }
    } else {
      wire = change.toJson();
    }
    final data = await _client.rpc('commit_notebook', params: {
      'p_notebook_id': notebookId,
      'p_expected_revision': expectedRevision,
      'p_request_id': requestId,
      'p_change': wire,
    });
    final outcome = CommitOutcome.fromJson(data as Map<String, dynamic>);
    // Answered (committed, conflict or rejected): the sealed bytes are no
    // longer needed. A thrown error never reaches here: the bytes stay.
    if (seals) await sealer.release(notebookId, requestId);
    return outcome;
  }

  Future<NotebookSnapshot?> getNotebookSnapshot(String notebookId) async {
    final sealer = _sealer;
    if (sealer != null) return sealer.readSnapshot(notebookId);
    final data = await _client.rpc('get_notebook_snapshot', params: {
      'p_notebook_id': notebookId,
    });
    if (data == null) return null; // not found, or not owned by the caller
    return NotebookSnapshot.fromJson(data as Map<String, dynamic>);
  }
}

/// A delta, not another full-notebook snapshot. Sealed so a caller handling
/// a [NotebookChange] gets an exhaustiveness check from the analyzer, the
/// same guarantee TypeScript's discriminated union gives the web client.
sealed class NotebookChange {
  const NotebookChange();
  Map<String, dynamic> toJson();
}

class FollowUpContent {
  final String question;
  final String reason;
  final List<String> targetEntityIds;
  const FollowUpContent({
    required this.question,
    required this.reason,
    required this.targetEntityIds,
  });
  factory FollowUpContent.fromJson(Map<String, dynamic> json) =>
      FollowUpContent(
        question: json['question'] as String,
        reason: json['reason'] as String,
        targetEntityIds: (json['targetEntityIds'] as List).cast<String>(),
      );
  Map<String, dynamic> toJson() => {
        'question': question,
        'reason': reason,
        'targetEntityIds': targetEntityIds
      };
}

class AskedQuestionContent {
  final String question;
  final List<String> targetEntityIds;
  const AskedQuestionContent(
      {required this.question, required this.targetEntityIds});
  factory AskedQuestionContent.fromJson(Map<String, dynamic> json) =>
      AskedQuestionContent(
        question: json['question'] as String,
        targetEntityIds: (json['targetEntityIds'] as List).cast<String>(),
      );
  Map<String, dynamic> toJson() =>
      {'question': question, 'targetEntityIds': targetEntityIds};
}

class ApplyTurnChange extends NotebookChange {
  final String entryText;
  final List<String> entryEntityIds;
  final List<String> entryRelationIds;
  final List<Entity> entities;
  final List<Relation> relations;
  final FollowUpContent? followUp;
  final AskedQuestionContent? askedQuestion;

  /// The conversation turn this entry comes from. Stored on the entry so
  /// deleting it can erase that turn's Mem0 memories (tagged by turn id).
  final String? turnId;

  /// LM-94: ids and the time are made on the phone (the server cannot look
  /// inside a sealed row, so it no longer makes them). Null in a change that
  /// has not been through the merge yet; `applyTurnChange` fills them in.
  final String? entryId;
  final DateTime? createdAt;
  final String? followUpId;
  final String? askedQuestionId;

  /// Asked questions beyond the newest 30 that this turn pushes out (the
  /// trim the server used to do inside `_commit_apply_turn`).
  final List<String> deleteAskedQuestionIds;

  const ApplyTurnChange({
    required this.entryText,
    required this.entryEntityIds,
    required this.entryRelationIds,
    required this.entities,
    required this.relations,
    this.followUp,
    this.askedQuestion,
    this.entryId,
    this.createdAt,
    this.followUpId,
    this.askedQuestionId,
    this.deleteAskedQuestionIds = const [],
    this.turnId,
  });

  ApplyTurnChange withTurnId(String? turnId) => copyWith(turnId: turnId);

  ApplyTurnChange copyWith({
    String? entryText,
    List<String>? entryEntityIds,
    List<String>? entryRelationIds,
    List<Entity>? entities,
    List<Relation>? relations,
    FollowUpContent? followUp,
    bool clearFollowUp = false,
    AskedQuestionContent? askedQuestion,
    bool clearAskedQuestion = false,
    String? entryId,
    DateTime? createdAt,
    String? followUpId,
    String? askedQuestionId,
    List<String>? deleteAskedQuestionIds,
    String? turnId,
  }) =>
      ApplyTurnChange(
        entryText: entryText ?? this.entryText,
        entryEntityIds: entryEntityIds ?? this.entryEntityIds,
        entryRelationIds: entryRelationIds ?? this.entryRelationIds,
        entities: entities ?? this.entities,
        relations: relations ?? this.relations,
        followUp: clearFollowUp ? null : (followUp ?? this.followUp),
        askedQuestion:
            clearAskedQuestion ? null : (askedQuestion ?? this.askedQuestion),
        entryId: entryId ?? this.entryId,
        createdAt: createdAt ?? this.createdAt,
        followUpId: followUpId ?? this.followUpId,
        askedQuestionId: askedQuestionId ?? this.askedQuestionId,
        deleteAskedQuestionIds:
            deleteAskedQuestionIds ?? this.deleteAskedQuestionIds,
        turnId: turnId ?? this.turnId,
      );

  factory ApplyTurnChange.fromJson(Map<String, dynamic> json) {
    if (json['kind'] != 'applyTurn') {
      throw const FormatException('Invalid apply-turn change');
    }
    final entry = (json['entry'] as Map).cast<String, dynamic>();
    return ApplyTurnChange(
      entryText: entry['text'] as String,
      entryEntityIds: (entry['entityIds'] as List?)?.cast<String>() ?? const [],
      entryRelationIds:
          (entry['relationIds'] as List?)?.cast<String>() ?? const [],
      entities: ((json['entities'] as List?) ?? const [])
          .map((value) =>
              Entity.fromJson((value as Map).cast<String, dynamic>()))
          .toList(growable: false),
      relations: ((json['relations'] as List?) ?? const [])
          .map((value) =>
              Relation.fromJson((value as Map).cast<String, dynamic>()))
          .toList(growable: false),
      followUp: json['followUp'] is Map
          ? FollowUpContent.fromJson(
              (json['followUp'] as Map).cast<String, dynamic>(),
            )
          : null,
      askedQuestion: json['askedQuestion'] is Map
          ? AskedQuestionContent.fromJson(
              (json['askedQuestion'] as Map).cast<String, dynamic>(),
            )
          : null,
      entryId: entry['id'] as String?,
      createdAt: entry['createdAt'] is String
          ? DateTime.parse(entry['createdAt'] as String)
          : null,
      followUpId: (json['followUp'] as Map?)?['id'] as String?,
      askedQuestionId: (json['askedQuestion'] as Map?)?['id'] as String?,
      deleteAskedQuestionIds:
          (json['deleteAskedQuestionIds'] as List?)?.cast<String>() ??
              const [],
      turnId: entry['turnId'] as String?,
    );
  }

  @override
  Map<String, dynamic> toJson() => {
        'kind': 'applyTurn',
        'entry': {
          if (entryId != null) 'id': entryId,
          'text': entryText,
          'entityIds': entryEntityIds,
          'relationIds': entryRelationIds,
          if (createdAt != null) 'createdAt': createdAt!.toUtc().toIso8601String(),
          if (turnId != null) 'turnId': turnId,
        },
        // Absent, never null: the server's upsert reads `value->'questions'`,
        // and a JSON null there is not SQL NULL — it raises 22023 inside the
        // apply block and the whole turn comes back as commitFailed.
        'entities': entities.map((e) => _withoutNulls(e.toJson())).toList(),
        'relations': relations.map((r) => _withoutNulls(r.toJson())).toList(),
        if (followUp != null)
          'followUp': {
            ...followUp!.toJson(),
            if (followUpId != null) 'id': followUpId,
          },
        if (askedQuestion != null)
          'askedQuestion': {
            ...askedQuestion!.toJson(),
            if (askedQuestionId != null) 'id': askedQuestionId,
          },
        if (deleteAskedQuestionIds.isNotEmpty)
          'deleteAskedQuestionIds': deleteAskedQuestionIds,
      };
}

Map<String, dynamic> _withoutNulls(Map<String, dynamic> json) =>
    json..removeWhere((_, value) => value == null);

/// A change of ciphertext rows (LM-92's `putEncrypted` kind): every text field
/// of every row is inside an envelope the server cannot open. Built by the
/// phone's sealer; [json] is the exact change that goes over the wire.
class PutEncryptedChange extends NotebookChange {
  const PutEncryptedChange(this.json);
  final Map<String, dynamic> json;

  factory PutEncryptedChange.fromJson(Map<String, dynamic> json) {
    if (json['kind'] != 'putEncrypted' && json['kind'] != 'applyTurnSealed') {
      throw const FormatException('Invalid sealed change');
    }
    return PutEncryptedChange(json);
  }

  @override
  Map<String, dynamic> toJson() => json;
}

/// The phone's half of the ciphertext store (LM-94): seals a merged turn and
/// opens a notebook's rows. See `lib/services/graph_sealing.dart`.
abstract interface class NotebookSealer {
  /// [change] sealed for [notebookId], once per [requestId]: a second call
  /// returns the first result byte for byte.
  Future<PutEncryptedChange> sealTurn({
    required String notebookId,
    required String requestId,
    required ApplyTurnChange change,
  });

  /// Drops the sealed bytes kept for [requestId] (its save was answered).
  Future<void> release(String notebookId, String requestId);

  /// The notebook's rows and revision, opened; null when not found.
  Future<NotebookSnapshot?> readSnapshot(String notebookId);
}

class AnswerFollowUpChange extends NotebookChange {
  final String followUpId;
  const AnswerFollowUpChange(this.followUpId);

  @override
  Map<String, dynamic> toJson() =>
      {'kind': 'answerFollowUp', 'followUpId': followUpId};
}

class ClearNotebookChange extends NotebookChange {
  const ClearNotebookChange();

  @override
  Map<String, dynamic> toJson() => {'kind': 'clearNotebook'};
}

/// The server's response to a commit attempt. Sealed for the same
/// exhaustiveness reason as [NotebookChange] — callers switch on it rather
/// than checking a status string.
sealed class CommitOutcome {
  const CommitOutcome();

  factory CommitOutcome.fromJson(Map<String, dynamic> json) {
    final status = json['status'] as String;
    switch (status) {
      case 'committed':
        final ids = json['ids'] as Map<String, dynamic>? ?? const {};
        return CommitCommitted(
          requestId: json['requestId'] as String,
          revision: (json['revision'] as num).toInt(),
          entryId: ids['entryId'] as String?,
          followUpId: ids['followUpId'] as String?,
          suppressedIds: [
            ...?(json['suppressedIds'] as List?)?.whereType<String>(),
          ],
        );
      case 'conflict':
        return CommitConflict(
            currentRevision: (json['currentRevision'] as num).toInt());
      case 'rejected':
        return CommitRejected(code: json['code'] as String);
      default:
        throw StateError('unknown commit outcome status: $status');
    }
  }
}

class CommitCommitted extends CommitOutcome {
  final String requestId;
  final int revision;
  final String? entryId;
  final String? followUpId;

  /// Ids in this commit the server dropped: removed or forgotten by the user.
  final List<String> suppressedIds;
  const CommitCommitted({
    required this.requestId,
    required this.revision,
    this.entryId,
    this.followUpId,
    this.suppressedIds = const [],
  });
}

class CommitConflict extends CommitOutcome {
  final int currentRevision;
  const CommitConflict({required this.currentRevision});
}

/// [code] is one of: invalidChange | notFound | requestIdReused | commitFailed.
class CommitRejected extends CommitOutcome {
  final String code;
  const CommitRejected({required this.code});
}

class NotebookSnapshot {
  final String notebookId;
  final int revision;
  final JournalState state;

  /// The notebook's newest asked questions (at most 30), newest first. Only
  /// the ciphertext reader fills this in (the plaintext snapshot has none that
  /// carry an id).
  final List<AskedQuestion> askedQuestions;
  const NotebookSnapshot({
    required this.notebookId,
    required this.revision,
    required this.state,
    this.askedQuestions = const [],
  });

  factory NotebookSnapshot.fromJson(Map<String, dynamic> json) {
    final stateJson = json['state'] as Map<String, dynamic>;
    final entriesJson = (stateJson['entries'] as List<dynamic>?) ?? const [];
    final entitiesJson =
        (stateJson['entities'] as Map<String, dynamic>?) ?? const {};
    final relationsJson =
        (stateJson['relations'] as Map<String, dynamic>?) ?? const {};
    final followUpsJson =
        (stateJson['followUps'] as List<dynamic>?) ?? const [];
    return NotebookSnapshot(
      notebookId: json['notebookId'] as String,
      revision: (json['revision'] as num).toInt(),
      state: JournalState(
        entries: entriesJson
            .map((e) => JournalEntry.fromJson(e as Map<String, dynamic>))
            .toList(),
        entities: {
          for (final entry in entitiesJson.entries)
            entry.key: Entity.fromJson(entry.value as Map<String, dynamic>),
        },
        relations: {
          for (final entry in relationsJson.entries)
            entry.key: Relation.fromJson(entry.value as Map<String, dynamic>),
        },
        followUps: followUpsJson
            .map((f) => FollowUp.fromJson(f as Map<String, dynamic>))
            .toList(),
      ),
    );
  }
}
