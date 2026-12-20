import '../models/asked_question.dart';
import '../models/entity.dart';
import '../models/graph_patch.dart';
import '../models/relation.dart';
import '../models/journal_state.dart';
import '../services/turn_journal_service.dart';
import 'apply_turn.dart';
import 'forgotten_text.dart';
import 'merge.dart' as merge_logic;
import 'turn_state.dart';

/// The extraction result a turn checkpointed, or null when it has none yet.
GraphPatch? checkpointedPatch(FinalizedTurn turn) {
  final stored = turn.extraction;
  return stored == null ? null : GraphPatch.fromJson(stored);
}

/// Merges [patch] for [turn] onto [state] and builds the exact commit
/// envelope to send against [expectedRevision].
///
/// Shared by the open notebook (`JournalNotifier._runCommit`) and the
/// headless finisher, so both prepare a turn by the same merge rules. The
/// envelope must be persisted before it is sent: an unknown outcome is
/// retried with this exact change under the turn's `commitRequestId`.
///
/// LM-94: the merge also applies the rules the server's `_commit_apply_turn`
/// used to apply ([applyTurnChange]), because the server holds only
/// ciphertext. It throws [InvalidChange] when the change breaks one.
/// [suppressed] holds ids and name slugs the user removed; [forgotten] is the
/// device's forgotten list (LM-96's interface).
({PreparedTurnCommit prepared, JournalState next}) prepareTurnCommit({
  required JournalState state,
  required FinalizedTurn turn,
  required GraphPatch patch,
  required int expectedRevision,
  Set<String> suppressed = const {},
  ForgottenText forgotten = const NoForgottenText(),
  List<AskedQuestion> askedQuestions = const [],
  String? Function(String slug)? userDescription,
  Map<String, Entity> known = const {},
  Map<String, Relation> knownRelations = const {},
}) {
  final result = merge_logic.merge(
    state,
    turn.transcript,
    patch,
    rules: SuppressionRules(suppressed: suppressed, forgotten: forgotten),
    askedQuestions: askedQuestions,
    userDescription: userDescription,
    // MVP: memory is readable on the server and merges across notebooks by id.
    readableIds: true,
    // LM-130: earlier-session entities and relations (declarations, supersedes).
    known: known,
    knownRelations: knownRelations,
  );
  return (
    prepared: PreparedTurnCommit(
      expectedRevision: expectedRevision,
      // The words stored in the entry lose the names of people forgotten (two
      // or more words, R34): nothing sealed afterwards names them. The turn id
      // goes on the entry so deleting it erases that turn's Mem0 memories.
      change: (forgotten.isEmpty
              ? result.change
              : result.change.copyWith(
                  entryText: forgotten.redactSaved(result.change.entryText)))
          .withTurnId(turn.turnId),
      entryId: result.entryId,
    ),
    next: result.next,
  );
}
