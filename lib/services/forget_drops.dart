import '../logic/forgotten_text.dart';
import '../logic/prepared_naming.dart';
import '../logic/turn_state.dart' show FinalizedTurn;
import 'turn_journal_service.dart';

/// Whether the commit sent under a request id for a notebook still waits for
/// its answer (its sealed bytes are kept, and a retry replays exactly them).
typedef HasPendingSealed = Future<bool> Function(
    String notebookId, String requestId);

/// Drops the sealed bytes waiting for an answer.
typedef ReleasePendingSealed = Future<void> Function(
    String notebookId, String requestId);

/// A prepared commit not yet sent that names a forgotten person (a name of two
/// or more words, R34) is dropped from [prepared], together with its copy in
/// the turn journal, so it is prepared again under the armed redactor. One
/// whose sealed bytes already wait is left: it replays unchanged and the
/// Forget's second pass rewrites what it sent.
///
/// Returns the ids of the turns dropped. The caller must roll back what the
/// first preparation changed locally (it merged into the open notebook's
/// state); reloading the snapshot does that and replays the pending turns.
Future<List<String>> dropPreparedNaming({
  required Map<String, PreparedTurnCommit> prepared,
  required Iterable<FinalizedTurn> pendingTurns,
  required ForgottenText forgotten,
  required HasPendingSealed hasPending,
  required TurnJournalService journal,
}) async {
  final dropped = <String>[];
  for (final entry in prepared.entries.toList()) {
    final turn =
        pendingTurns.where((t) => t.turnId == entry.key).firstOrNull;
    if (turn == null || await hasPending(turn.notebookId, turn.commitRequestId)) {
      continue;
    }
    if (!preparedNamesForgotten(entry.value.change, forgotten)) continue;
    prepared.remove(entry.key);
    await journal.clearPreparedCommit(
        notebookId: turn.notebookId, turnId: turn.turnId);
    dropped.add(entry.key);
  }
  return dropped;
}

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
