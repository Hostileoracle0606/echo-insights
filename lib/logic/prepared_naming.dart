import '../services/notebook_commit_service.dart';
import 'forgotten_text.dart';

/// Whether [change] carries the name of someone forgotten that is erased from
/// saved words: the entry's words, a follow-up's or question's words, a target
/// id, or the entry's links (an entity id, or a relation id made of ids).
///
/// Only names of two or more words count (R34): a one-word name such as "Will"
/// is kept in saved words on purpose, so a commit that only has it is not
/// worth dropping and merging again. Such a commit is dropped and prepared
/// again once the person is on the forgotten list, so the merge redacts it.
bool preparedNamesForgotten(ApplyTurnChange change, ForgottenText forgotten) {
  if (forgotten.isEmpty) return false;
  bool text(String value) => forgotten.redactSaved(value) != value;
  bool ids(Iterable<String> values) => values.any(forgotten.hasSavedSlug);
  bool relationIds(Iterable<String> values) => values.any((id) =>
      forgotten.hasSavedSlug(id) ||
      id.split('__').any(forgotten.hasSavedSlug));

  final followUp = change.followUp;
  final asked = change.askedQuestion;
  return text(change.entryText) ||
      ids(change.entryEntityIds) ||
      relationIds(change.entryRelationIds) ||
      (followUp != null &&
          (text(followUp.question) ||
              text(followUp.reason) ||
              ids(followUp.targetEntityIds))) ||
      (asked != null && (text(asked.question) || ids(asked.targetEntityIds))) ||
      change.entities.any((e) => forgotten.hasSavedSlug(e.id) || text(e.name));
}
