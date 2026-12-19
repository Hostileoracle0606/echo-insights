import '../services/notebook_commit_service.dart';
import 'forgotten_text.dart';

/// Whether [change] names someone forgotten anywhere: the entry's words, a
/// follow-up's or question's words, a target id, or the entry's links (an
/// entity id, or a relation id made of ids). A prepared commit like that must
/// not be sealed and sent: it is dropped and prepared again once the person is
/// on the forgotten list, so the merge redacts it.
bool preparedNamesForgotten(ApplyTurnChange change, ForgottenText forgotten) {
  if (forgotten.isEmpty) return false;
  bool ids(Iterable<String> values) =>
      values.any((id) => forgotten.hasSlug(id));
  bool relationIds(Iterable<String> values) => values.any((id) =>
      forgotten.hasSlug(id) ||
      id.split('__').any((part) => forgotten.hasSlug(part)));

  final followUp = change.followUp;
  final asked = change.askedQuestion;
  return forgotten.names(change.entryText) ||
      ids(change.entryEntityIds) ||
      relationIds(change.entryRelationIds) ||
      (followUp != null &&
          (forgotten.names(followUp.question) ||
              forgotten.names(followUp.reason) ||
              ids(followUp.targetEntityIds))) ||
      (asked != null &&
          (forgotten.names(asked.question) || ids(asked.targetEntityIds))) ||
      change.entities.any((e) => forgotten.hasSlug(e.id) || forgotten.names(e.name));
}
