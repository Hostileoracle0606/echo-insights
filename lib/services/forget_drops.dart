import 'package:flutter/foundation.dart' show debugPrint;

import '../logic/forgotten_text.dart';
import '../logic/prepared_naming.dart';
import '../logic/turn_state.dart' show FinalizedTurn;
import '../models/relation.dart';
import 'turn_journal_service.dart';

/// A Forget that could not finish now (offline, or a commit still waiting for
/// its answer). The person's name is already blocked on this phone; the rest
/// finishes when the user tries again online.
class ForgetPendingException implements Exception {
  const ForgetPendingException();

  static const message =
      "We've stopped using their name. Finish forgetting when you're online.";

  @override
  String toString() => 'ForgetPendingException';
}

/// Whether the commit sent under a request id for a notebook still waits for
/// its answer (its sealed bytes are kept, and a retry replays exactly them).
typedef HasPendingSealed = Future<bool> Function(
    String notebookId, String requestId);

/// Drops the sealed bytes waiting for an answer.
typedef ReleasePendingSealed = Future<void> Function(
    String notebookId, String requestId);

/// Turns journalled for OTHER notebooks (not open now) may have sealed bytes
/// waiting for an answer that name the person: a later catch-up would replay
/// them. For each such turn (its words or prepared commit name her, and sealed
/// bytes wait) the bytes and the prepared commit are deleted, so catch-up
/// prepares it again redacted. If the first attempt did reach the server, the
/// resend is refused as a reused request id and the turn is dropped as already
/// saved, and the Forget's second pass rewrites what was saved.
///
/// Returns how many turns were cleared.
Future<int> clearOtherNotebookPending({
  required TurnJournalService journal,
  required String? activeNotebookId,
  required ForgottenText forgotten,
  required HasPendingSealed hasPending,
  required ReleasePendingSealed release,
}) async {
  var cleared = 0;
  for (final notebookId in await journal.listNotebookIdsWithTurns()) {
    if (notebookId == activeNotebookId) continue;
    for (final checkpoint in await journal.loadCheckpoints(notebookId)) {
      final turn = checkpoint.turn;
      if (!await hasPending(notebookId, turn.commitRequestId)) continue;
      final prepared = checkpoint.preparedCommit;
      final names = forgotten.redactSaved(turn.transcript) != turn.transcript ||
          (prepared != null && preparedNamesForgotten(prepared.change, forgotten));
      if (!names) continue;
      await release(notebookId, turn.commitRequestId);
      await journal.clearPreparedCommit(
          notebookId: notebookId, turnId: turn.turnId);
      cleared += 1;
    }
  }
  return cleared;
}

/// [prepared] with the forgotten person taken out, completely: her entities
/// and relations are dropped (by id, name, source or target), the descriptions,
/// notes and questions of what stays lose her name, the entry's words lose it
/// (two or more words, R34), her ids leave the entry's links, and a follow-up
/// or question that names or targets her is not sent. Afterwards
/// [preparedNamesForgotten] is false. No network, no I/O: this is what runs when
/// nothing else can, and what the send-time gate falls back on.
PreparedTurnCommit redactedForForget(
    PreparedTurnCommit prepared, ForgottenText forgotten) {
  final c = prepared.change;
  bool text(String v) => forgotten.redactSaved(v) != v;
  bool ids(Iterable<String> v) => v.any(forgotten.hasSavedSlug);
  bool relationIdNames(String id) =>
      forgotten.hasSlug(id) || id.split('__').any(forgotten.hasSlug);

  final goneEntities = {
    for (final e in c.entities)
      if (forgotten.hasSlug(e.id) || forgotten.names(e.name)) e.id,
  };
  final entities = [
    for (final e in c.entities)
      if (!goneEntities.contains(e.id))
        e.copyWith(
          description: e.description == null
              ? null
              : forgotten.redact(e.description!),
          metadata: (forgotten.redactJson(e.metadata) as Map).cast<String, dynamic>(),
          questions: e.questions == null
              ? null
              : [for (final q in e.questions!) forgotten.redact(q)],
        ),
  ];
  final goneRelations = {
    for (final r in c.relations)
      if (relationIdNames(r.id) ||
          forgotten.hasSlug(r.source) ||
          forgotten.hasSlug(r.target) ||
          goneEntities.contains(r.source) ||
          goneEntities.contains(r.target))
        r.id,
  };
  final relations = [
    for (final r in c.relations)
      if (!goneRelations.contains(r.id))
        Relation(
          id: r.id,
          source: r.source,
          target: r.target,
          label: r.label,
          metadata: (forgotten.redactJson(r.metadata) as Map).cast<String, dynamic>(),
          createdAt: r.createdAt,
          supersededAt: r.supersededAt,
        ),
  ];
  final followUp = c.followUp;
  final asked = c.askedQuestion;
  return PreparedTurnCommit(
    expectedRevision: prepared.expectedRevision,
    entryId: prepared.entryId,
    change: c.copyWith(
      entryText: forgotten.redactSaved(c.entryText),
      entryEntityIds: [
        for (final id in c.entryEntityIds)
          if (!goneEntities.contains(id) && !forgotten.hasSlug(id)) id,
      ],
      entryRelationIds: [
        for (final id in c.entryRelationIds)
          if (!goneRelations.contains(id) && !relationIdNames(id)) id,
      ],
      entities: entities,
      relations: relations,
      clearFollowUp: followUp != null &&
          (text(followUp.question) ||
              text(followUp.reason) ||
              ids(followUp.targetEntityIds) ||
              followUp.targetEntityIds.any(goneEntities.contains)),
      clearAskedQuestion: asked != null &&
          (text(asked.question) ||
              ids(asked.targetEntityIds) ||
              asked.targetEntityIds.any(goneEntities.contains)),
    ),
  );
}

/// The send-time gate: [prepared] as it is when it names no one forgotten,
/// otherwise [redactedForForget] of it. Whatever path a commit took to get
/// here (a timeout, a journal write that failed, one nobody thought of), it is
/// checked against the forget list as it is when it is sent.
PreparedTurnCommit gatePrepared(
    PreparedTurnCommit prepared, ForgottenText forgotten) {
  if (!preparedNamesForgotten(prepared.change, forgotten)) return prepared;
  return redactedForForget(prepared, forgotten);
}

/// The send-time gate with the pending check: if sealed bytes already wait for
/// this request they replay unchanged, so [prepared] is returned as it is;
/// otherwise it is passed through [gatePrepared]. If whether bytes wait CANNOT
/// be told ([hasPending] throws) this throws too: the caller fails the send and
/// retries later rather than guessing.
Future<PreparedTurnCommit> gateForSend({
  required PreparedTurnCommit prepared,
  required ForgottenText forgotten,
  required HasPendingSealed hasPending,
  required String notebookId,
  required String requestId,
}) async {
  if (await hasPending(notebookId, requestId)) return prepared;
  return gatePrepared(prepared, forgotten);
}

/// Redacts, in memory, every prepared commit that names her (except those whose
/// sealed bytes already wait: they replay unchanged and the second pass
/// rewrites them), then tries to keep the journal copies in step. The
/// in-memory copy is what gets sent; a failed journal write only logs (the
/// send-time gate checks again). No network. Returns the turn ids redacted.
Future<List<String>> redactPreparedNaming({
  required Map<String, PreparedTurnCommit> prepared,
  required Iterable<FinalizedTurn> pendingTurns,
  required ForgottenText forgotten,
  required HasPendingSealed hasPending,
  required TurnJournalService journal,
}) async {
  final redacted = <String, FinalizedTurn>{};
  for (final entry in prepared.entries.toList()) {
    final turn = pendingTurns.where((t) => t.turnId == entry.key).firstOrNull;
    if (turn == null) continue;
    bool waiting;
    try {
      waiting = await hasPending(turn.notebookId, turn.commitRequestId);
    } catch (_) {
      waiting = false;
    }
    if (waiting || !preparedNamesForgotten(entry.value.change, forgotten)) {
      continue;
    }
    prepared[entry.key] = redactedForForget(entry.value, forgotten);
    redacted[entry.key] = turn;
  }
  // Every commit is redacted above before any is written.
  for (final entry in redacted.entries) {
    try {
      await journal.persistPreparedCommit(
          turn: entry.value, preparedCommit: prepared[entry.key]!);
    } catch (error) {
      debugPrint('forget: journal copy not updated (${error.runtimeType})');
    }
  }
  return redacted.keys.toList();
}

/// Makes sure no prepared commit that names the person is sent as it is, in
/// an order that strands no turn:
///
/// 1. find the ones that name her (not those whose sealed bytes already wait);
/// 2. reload the snapshot ([reloadSnapshot], true on success), which rolls back
///    the optimistic merge they made and replays the pending turns. The held
///    turns have not resumed yet, so they will prepare on the reloaded state;
/// 3. only then drop the commits and their journal copies.
///
/// If the reload fails (offline) nothing is dropped: every commit is redacted
/// in memory first ([redactPreparedNaming]), the journal copies after, and a
/// [ForgetPendingException] says the Forget could not finish. The held turns
/// resume with what they have, so none waits for a reload that never comes.
Future<void> reconcilePreparedForForget({
  required Map<String, PreparedTurnCommit> prepared,
  required Iterable<FinalizedTurn> pendingTurns,
  required ForgottenText forgotten,
  required HasPendingSealed hasPending,
  required TurnJournalService journal,
  required Future<bool> Function() reloadSnapshot,
}) async {
  final naming = <String, FinalizedTurn>{};
  for (final entry in prepared.entries) {
    final turn = pendingTurns.where((t) => t.turnId == entry.key).firstOrNull;
    if (turn == null || await hasPending(turn.notebookId, turn.commitRequestId)) {
      continue;
    }
    if (preparedNamesForgotten(entry.value.change, forgotten)) {
      naming[entry.key] = turn;
    }
  }
  if (naming.isEmpty) return;

  if (!await reloadSnapshot()) {
    await redactPreparedNaming(
      prepared: prepared,
      pendingTurns: pendingTurns,
      forgotten: forgotten,
      hasPending: hasPending,
      journal: journal,
    );
    throw const ForgetPendingException();
  }
  for (final entry in naming.entries) {
    prepared.remove(entry.key);
  }
  for (final entry in naming.entries) {
    try {
      await journal.clearPreparedCommit(
          notebookId: entry.value.notebookId, turnId: entry.key);
    } catch (error) {
      // The in-memory commit is gone; a stale journal copy is caught by the
      // send-time gate if it is ever restored.
      debugPrint('forget: journal copy not cleared (${error.runtimeType})');
    }
  }
}

