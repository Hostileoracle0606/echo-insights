import 'package:uuid/uuid.dart';

import '../models/asked_question.dart';
import '../models/entity.dart';
import '../models/follow_up.dart';
import '../models/journal_entry.dart';
import '../models/journal_state.dart';
import '../models/relation.dart';
import '../services/notebook_commit_service.dart';
import 'forgotten_text.dart';
import 'slugify.dart';

/// LM-94: the SQL `_commit_apply_turn` chain, on the phone.
///
/// The server holds only ciphertext now, so it can no longer check a turn's
/// rows, drop what the user removed or forgot, or decide which description
/// wins. This file is where those rules live. It is pure: it takes the
/// notebook's decrypted rows and a change, and returns the cleaned change and
/// the rows after it. Sealing and sending are elsewhere
/// (`lib/services/graph_sealing.dart`).
///
/// The SQL it replaces, newest definition of each layer:
///
/// * `_commit_apply_turn` (outer, `20261112100000_forget_everywhere.sql`):
///   renamed ids that spelled a forgotten name. **Dropped**: entity ids are
///   random now, so an id cannot spell a name (see [applyTurnChange]).
/// * `_commit_apply_turn_redacted` (`20261104000900_forget_residual.sql`):
///   R3 (the same person under another id), dropping follow-ups and asked
///   questions that name someone forgotten, redacting entity and relation
///   text. **Ported** (the redaction itself is [ForgottenText], LM-96).
/// * `_commit_apply_turn_core` (`20261104000200_forget_person.sql`, wrapped by
///   `20261104000800_forget_scope.sql`): the suppression drop, validation,
///   the upserts, the 30-question trim. **Ported.**
/// * `_commit_check_caps` (LM-46): the field caps. **Ported** as [validate];
///   the server now checks only ciphertext sizes.

/// A change the phone refuses to seal: what the server called `invalidChange`.
/// The message names the rule, never the content.
class InvalidChange implements Exception {
  const InvalidChange(this.message);
  final String message;

  @override
  String toString() => 'InvalidChange: $message';
}

typedef NewId = String Function();

const _uuid = Uuid();

/// A fresh random id (a version 4 UUID).
String newUuid() => _uuid.v4();

/// What the user removed or forgot, as the merge sees it.
class SuppressionRules {
  const SuppressionRules({
    this.suppressed = const {},
    this.forgotten = const NoForgottenText(),
  });

  /// Ids and name slugs the user removed from memory (and forgot, on this
  /// phone). An entity is dropped when its id or the slug of its name is here.
  final Set<String> suppressed;

  /// The forgotten list (LM-96's interface; see [ForgottenText]).
  final ForgottenText forgotten;

  bool covers(String slug) => suppressed.contains(slug) || forgotten.hasSlug(slug);
}

/// The result of [applyTurnChange].
class AppliedTurn {
  const AppliedTurn({
    required this.change,
    required this.next,
    required this.askedQuestions,
    required this.suppressedIds,
  });

  /// The change after the rules: suppressed rows and ids gone, forgotten names
  /// redacted, the device-made ids and time filled in, the trim listed.
  final ApplyTurnChange change;

  /// The notebook's rows after the change.
  final JournalState next;

  /// The notebook's asked questions after the change (newest first, at most
  /// 30).
  final List<AskedQuestion> askedQuestions;

  /// The ids in the incoming change that were dropped because the user
  /// removed or forgot them. The server used to return these as
  /// `suppressedIds` so the phone dropped them from view.
  final List<String> suppressedIds;
}

const _entityTypes = {
  'person', 'place', 'organization', 'project', 'event', 'activity', //
  'concept', 'emotion', 'other',
};

// LM-46's field caps (`_commit_check_caps`), counted in characters. The
// server checks only the size of the ciphertext now.
const maxEntityName = 200;
const maxEntityDescription = 2000;
const maxEntityQuestions = 20;
const maxEntityQuestion = 500;
const maxRelationLabel = 200;
const maxFollowUpText = 1000;
const maxEntryText = 8000;
const maxRowsPerList = 50;
const maxAskedQuestions = 30;

int _chars(String s) => s.runes.length;

/// Parses [json] as a plaintext apply-turn change, or throws
/// [InvalidChange]. The shape rules of `_commit_check_caps`: the change is an
/// object, `entities` and `relations` are arrays of objects, `followUp` and
/// `askedQuestion` are objects, an entity's `questions` is an array of
/// strings.
ApplyTurnChange parseApplyTurn(Object? json, {DateTime? now}) {
  if (json is! Map) throw const InvalidChange('change must be an object');
  final stamp = (now ?? DateTime.now()).toUtc().toIso8601String();
  final map = Map<String, dynamic>.of(json.cast<String, dynamic>());
  if (map['kind'] != 'applyTurn') {
    throw const InvalidChange('unknown kind');
  }
  for (final field in const ['entities', 'relations']) {
    final value = map[field];
    if (value != null && value is! List) {
      throw InvalidChange('$field must be an array');
    }
    if (value is List && value.any((v) => v is! Map)) {
      throw InvalidChange('$field must be objects');
    }
  }
  for (final field in const ['followUp', 'askedQuestion']) {
    final value = map[field];
    if (value != null && value is! Map) {
      throw InvalidChange('$field must be an object');
    }
  }
  if (map['entry'] is! Map) throw const InvalidChange('entry is required');
  for (final e in (map['entities'] as List?) ?? const []) {
    final questions = (e as Map)['questions'];
    if (questions != null &&
        (questions is! List || questions.any((q) => q is! String))) {
      throw const InvalidChange('an entity exceeds its field limits');
    }
  }
  // The server filled the fields a sender may leave out (metadata, times, the
  // mention count) from column defaults; so does this.
  map['entities'] = [
    for (final e in (map['entities'] as List?) ?? const [])
      {
        'metadata': <String, dynamic>{},
        'firstSeen': stamp,
        'lastSeen': stamp,
        'mentions': 1,
        ...(e as Map).cast<String, dynamic>(),
      },
  ];
  map['relations'] = [
    for (final r in (map['relations'] as List?) ?? const [])
      {
        'metadata': <String, dynamic>{},
        'createdAt': stamp,
        ...(r as Map).cast<String, dynamic>(),
      },
  ];
  try {
    return ApplyTurnChange.fromJson(map);
  } on InvalidChange {
    rethrow;
  } catch (_) {
    // A missing field, a wrong type, an unknown entity type: the same refusal
    // the server's checks gave, with no echo of the input.
    throw const InvalidChange('change is malformed');
  }
}

/// The field and shape rules that `_commit_check_caps` and the core function
/// checked, on a change that has been through the suppression drop.
/// [knownEntityIds] and [knownRelationIds] are the notebook's own rows (so a
/// relation may end at an entity that arrived in an earlier turn).
void validate(
  ApplyTurnChange change, {
  required Set<String> knownEntityIds,
  required Set<String> knownRelationIds,
}) {
  final text = change.entryText;
  if (text.trim().isEmpty) {
    throw const InvalidChange('entry.text is required');
  }
  if (_chars(text) > maxEntryText) {
    throw const InvalidChange('entry.text too long');
  }
  if (change.entities.length > maxRowsPerList ||
      change.relations.length > maxRowsPerList) {
    throw const InvalidChange('too many entities/relations in one commit');
  }

  for (final e in change.entities) {
    if (e.id.isEmpty || e.name.isEmpty) {
      throw const InvalidChange('bad entity');
    }
    if (_chars(e.name) > maxEntityName ||
        _chars(e.description ?? '') > maxEntityDescription ||
        (e.questions?.length ?? 0) > maxEntityQuestions ||
        (e.questions ?? const []).any((q) => _chars(q) > maxEntityQuestion)) {
      throw const InvalidChange('an entity exceeds its field limits');
    }
    if (!_entityTypes.contains(e.type.name)) {
      throw const InvalidChange('bad entity');
    }
  }

  final incomingEntities = {for (final e in change.entities) e.id};
  final incomingRelations = {for (final r in change.relations) r.id};
  bool entityKnown(String id) =>
      incomingEntities.contains(id) || knownEntityIds.contains(id);

  for (final r in change.relations) {
    if (r.id.isEmpty || r.label.isEmpty) {
      throw const InvalidChange('bad relation');
    }
    if (_chars(r.label) > maxRelationLabel) {
      throw const InvalidChange('a relation label is too long');
    }
    if (!entityKnown(r.source) || !entityKnown(r.target)) {
      throw const InvalidChange('relation endpoint not found');
    }
  }
  for (final id in change.entryEntityIds) {
    if (!entityKnown(id)) {
      throw const InvalidChange('entry references unknown entity');
    }
  }
  for (final id in change.entryRelationIds) {
    if (!incomingRelations.contains(id) && !knownRelationIds.contains(id)) {
      throw const InvalidChange('entry references unknown relation');
    }
  }

  final followUp = change.followUp;
  if (followUp != null) {
    if (followUp.question.isEmpty) {
      throw const InvalidChange('followUp.question is required');
    }
    if (_chars(followUp.question) > maxFollowUpText ||
        _chars(followUp.reason) > maxFollowUpText) {
      throw const InvalidChange('followUp text is too long');
    }
  }
  final asked = change.askedQuestion;
  if (asked != null) {
    if (asked.question.isEmpty) {
      throw const InvalidChange('askedQuestion.question is required');
    }
    if (_chars(asked.question) > maxFollowUpText) {
      throw const InvalidChange('askedQuestion text is too long');
    }
  }
}

List<T> _distinct<T>(Iterable<T> items) => [
      for (final item in items.toSet()) item,
    ];

/// Applies [change] to the notebook's decrypted rows [state] under [rules].
///
/// [askedQuestions] are the notebook's current asked questions (for the trim
/// to the newest 30). [userDescription] answers "did the user write a
/// description for this person in another notebook?" by the slug of the
/// name: the SQL looked up the same id in `entities` across the user's
/// notebooks. Nothing builds that cross-notebook lookup on the phone yet (it
/// is the device-side merged graph, LM-95), so production passes none.
///
/// Throws [InvalidChange] when the change breaks a rule.
AppliedTurn applyTurnChange({
  required JournalState state,
  required ApplyTurnChange change,
  SuppressionRules rules = const SuppressionRules(),
  List<AskedQuestion> askedQuestions = const [],
  String? Function(String slug)? userDescription,
  NewId newId = newUuid,
  DateTime? now,
}) {
  final forgotten = rules.forgotten;
  final hasForgotten = !forgotten.isEmpty;
  final at = (change.createdAt ?? now ?? DateTime.now()).toUtc();

  // ── suppression (LM-29 / LM-49 / R3) ──────────────────────────────────────
  // Every id the change mentions, as the SQL gathered them.
  final mentioned = <String>{
    for (final e in change.entities) e.id,
    for (final r in change.relations) ...[r.source, r.target],
    ...change.entryEntityIds,
    ...?change.followUp?.targetEntityIds,
    ...?change.askedQuestion?.targetEntityIds,
  };
  final suppressed = <String>{
    for (final id in mentioned)
      if (rules.covers(id)) id,
  };
  // R3: the same person under another id. An incoming entity whose NAME is
  // removed or forgotten is dropped, whatever id the sender gave it, and so
  // is one whose name is nothing but a forgotten name.
  for (final e in change.entities) {
    final slug = slugify(e.name);
    if (rules.covers(slug) ||
        (hasForgotten && forgotten.redact(e.name).trim() == forgottenStandIn)) {
      suppressed.add(e.id);
    }
  }

  var entities = [
    for (final e in change.entities)
      if (!suppressed.contains(e.id)) e,
  ];
  final droppedRelationIds = {
    for (final r in change.relations)
      if (suppressed.contains(r.source) || suppressed.contains(r.target)) r.id,
  };
  var relations = [
    for (final r in change.relations)
      if (!droppedRelationIds.contains(r.id)) r,
  ];
  var entryEntityIds = [
    for (final id in change.entryEntityIds)
      if (!suppressed.contains(id)) id,
  ];
  var entryRelationIds = [
    for (final id in change.entryRelationIds)
      if (!droppedRelationIds.contains(id)) id,
  ];
  var followUp = change.followUp == null
      ? null
      : FollowUpContent(
          question: change.followUp!.question,
          reason: change.followUp!.reason,
          targetEntityIds: [
            for (final id in change.followUp!.targetEntityIds)
              if (!suppressed.contains(id)) id,
          ],
        );
  var asked = change.askedQuestion == null
      ? null
      : AskedQuestionContent(
          question: change.askedQuestion!.question,
          targetEntityIds: [
            for (final id in change.askedQuestion!.targetEntityIds)
              if (!suppressed.contains(id)) id,
          ],
        );

  // ── forgotten names (the `_redacted` layer) ───────────────────────────────
  if (hasForgotten) {
    // A follow-up or asked question that targets someone forgotten, or whose
    // words name them, is dropped whole.
    if (followUp != null &&
        (change.followUp!.targetEntityIds.any(forgotten.hasSlug) ||
            forgotten.names(followUp.question) ||
            forgotten.names(followUp.reason))) {
      followUp = null;
    }
    if (asked != null &&
        (change.askedQuestion!.targetEntityIds.any(forgotten.hasSlug) ||
            forgotten.names(asked.question))) {
      asked = null;
    }
    // Free text in an entity (its id and type stay) and in relation metadata
    // (the label stays, as in the SQL), whatever the key.
    entities = [
      for (final e in entities)
        Entity(
          id: e.id,
          name: forgotten.redact(e.name),
          type: e.type,
          description:
              e.description == null ? null : forgotten.redact(e.description!),
          descriptionSource: e.descriptionSource,
          metadata: (forgotten.redactJson(e.metadata) as Map).cast<String, dynamic>(),
          mentions: e.mentions,
          firstSeen: e.firstSeen,
          lastSeen: e.lastSeen,
          questions: e.questions == null
              ? null
              : [for (final q in e.questions!) forgotten.redact(q)],
        ),
    ];
    relations = [
      for (final r in relations)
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
  }

  // ── the ids and the time the server used to make ─────────────────────────
  final entryId = change.entryId ?? newId();
  final followUpId = followUp == null ? null : (change.followUpId ?? newId());
  final askedId = asked == null ? null : (change.askedQuestionId ?? newId());

  // ── asked questions: newest 30 per notebook ──────────────────────────────
  var allAsked = [...askedQuestions];
  var deleteAsked = <String>[];
  if (asked != null) {
    allAsked.add(AskedQuestion(
      id: askedId!,
      question: asked.question,
      targetEntityIds: asked.targetEntityIds,
      askedAt: at,
    ));
    allAsked.sort((a, b) => b.askedAt.compareTo(a.askedAt));
    if (allAsked.length > maxAskedQuestions) {
      deleteAsked = [
        for (final q in allAsked.skip(maxAskedQuestions))
          if (q.id != askedId) q.id,
      ];
      allAsked = allAsked.take(maxAskedQuestions).toList();
    }
  }

  final cleaned = ApplyTurnChange(
    entryText: change.entryText,
    entryEntityIds: _distinct(entryEntityIds),
    entryRelationIds: _distinct(entryRelationIds),
    entities: entities,
    relations: relations,
    followUp: followUp,
    askedQuestion: asked,
    entryId: entryId,
    createdAt: at,
    followUpId: followUpId,
    askedQuestionId: askedId,
    deleteAskedQuestionIds: deleteAsked,
    turnId: change.turnId,
  );

  validate(
    cleaned,
    knownEntityIds: state.entities.keys.toSet(),
    knownRelationIds: state.relations.keys.toSet(),
  );

  // ── apply ────────────────────────────────────────────────────────────────
  final nextEntities = Map<String, Entity>.from(state.entities);
  for (final e in cleaned.entities) {
    final existing = nextEntities[e.id];
    if (existing == null) {
      // LM-29: a new row whose person the user already described elsewhere
      // starts from that text and stays user-written.
      final inherited = userDescription?.call(slugify(e.name));
      nextEntities[e.id] = Entity(
        id: e.id,
        name: e.name,
        type: e.type,
        description: inherited ?? e.description,
        descriptionSource: inherited != null ? 'user' : 'extracted',
        metadata: e.metadata,
        mentions: e.mentions,
        firstSeen: e.firstSeen,
        lastSeen: e.lastSeen,
        questions: e.questions,
      );
    } else {
      // LM-29: extraction never overwrites what the user wrote, and the
      // upsert never changes who wrote the description.
      nextEntities[e.id] = Entity(
        id: e.id,
        name: e.name,
        type: e.type,
        description: existing.descriptionSource == 'user'
            ? existing.description
            : e.description,
        descriptionSource: existing.descriptionSource,
        metadata: e.metadata,
        mentions: e.mentions,
        firstSeen: existing.firstSeen,
        lastSeen: e.lastSeen,
        questions: e.questions,
      );
    }
  }
  final nextRelations = Map<String, Relation>.from(state.relations);
  for (final r in cleaned.relations) {
    final existing = nextRelations[r.id];
    // A relation's ends and label never change for an existing row; only its
    // metadata and whether it is superseded do.
    nextRelations[r.id] = existing == null
        ? r
        : Relation(
            id: existing.id,
            source: existing.source,
            target: existing.target,
            label: existing.label,
            metadata: r.metadata,
            createdAt: existing.createdAt,
            supersededAt: r.supersededAt,
          );
  }
  final entry = JournalEntry(
    id: entryId,
    text: cleaned.entryText,
    createdAt: at,
    entityIds: cleaned.entryEntityIds,
    relationIds: cleaned.entryRelationIds,
  );
  final nextFollowUps = [
    if (followUp != null)
      FollowUp(
        id: followUpId!,
        question: followUp.question,
        reason: followUp.reason,
        targetEntityIds: followUp.targetEntityIds,
        createdAt: at,
        answered: false,
      ),
    ...state.followUps,
  ];

  return AppliedTurn(
    change: cleaned,
    next: state.copyWith(
      entries: [entry, ...state.entries],
      entities: nextEntities,
      relations: nextRelations,
      followUps: nextFollowUps,
    ),
    askedQuestions: allAsked,
    suppressedIds: suppressed.toList()..sort(),
  );
}
