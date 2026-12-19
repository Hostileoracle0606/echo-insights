import '../logic/forgotten_text.dart';
import '../logic/prepared_naming.dart';
import '../logic/turn_state.dart' show FinalizedTurn;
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

/// [prepared] with the forgotten person taken out in place: the entry's words
/// lose the name (two or more words, R34), her ids leave the entry's links,
/// and a follow-up or question that names or targets her is not sent. Used when
/// the commit cannot be prepared again right now (offline), so that what is
/// sent when it resumes does not name her, and no turn is stranded.
PreparedTurnCommit redactedForForget(
    PreparedTurnCommit prepared, ForgottenText forgotten) {
  final c = prepared.change;
  bool text(String v) => forgotten.redactSaved(v) != v;
  bool ids(Iterable<String> v) => v.any(forgotten.hasSavedSlug);
  final followUp = c.followUp;
  final asked = c.askedQuestion;
  return PreparedTurnCommit(
    expectedRevision: prepared.expectedRevision,
    entryId: prepared.entryId,
    change: c.copyWith(
      entryText: forgotten.redactSaved(c.entryText),
      entryEntityIds: [
        for (final id in c.entryEntityIds)
          if (!forgotten.hasSavedSlug(id)) id,
      ],
      entryRelationIds: [
        for (final id in c.entryRelationIds)
          if (!forgotten.hasSavedSlug(id) &&
              !id.split('__').any(forgotten.hasSavedSlug))
            id,
      ],
      clearFollowUp: followUp != null &&
          (text(followUp.question) ||
              text(followUp.reason) ||
              ids(followUp.targetEntityIds)),
      clearAskedQuestion: asked != null &&
          (text(asked.question) || ids(asked.targetEntityIds)),
    ),
  );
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
/// If the reload fails (offline) nothing is dropped, the commits stay and are
/// redacted in place, in memory and in the journal, and a
/// [ForgetPendingException] says the Forget could not finish: the held turns
/// resume with what they have and none is left waiting for a reload.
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
    for (final entry in naming.entries) {
      final safe = redactedForForget(prepared[entry.key]!, forgotten);
      prepared[entry.key] = safe;
      await journal.persistPreparedCommit(
          turn: entry.value, preparedCommit: safe);
    }
    throw const ForgetPendingException();
  }
  for (final entry in naming.entries) {
    prepared.remove(entry.key);
    await journal.clearPreparedCommit(
        notebookId: entry.value.notebookId, turnId: entry.key);
  }
}
