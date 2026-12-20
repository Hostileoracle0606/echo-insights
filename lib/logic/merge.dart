import '../models/asked_question.dart';
import '../models/entity.dart';
import '../models/graph_patch.dart';
import '../models/journal_state.dart';
import '../models/relation.dart';
import '../services/notebook_commit_service.dart';
import 'apply_turn.dart';
import 'slugify.dart';

const _maxQuestionsPerEntity = 8;

// slugify() is a stack of regular expressions and merge() slugs every name in
// the notebook on every turn to find same-name rows. Names rarely change, so
// each slug is remembered (bounded; cleared when full).
final Map<String, String> _slugs = {};
const _slugCacheMax = 20000;

String _slugOf(String name) {
  final known = _slugs[name];
  if (known != null) return known;
  if (_slugs.length >= _slugCacheMax) _slugs.clear();
  return _slugs[name] = slugify(name);
}

List<String>? _mergeQuestions(List<String>? existing, List<String>? incoming) {
  if ((existing == null || existing.isEmpty) &&
      (incoming == null || incoming.isEmpty)) {
    return existing;
  }
  final seen = <String>{};
  final merged = <String>[];
  for (final q in [...(incoming ?? []), ...(existing ?? [])]) {
    final key = q.trim().toLowerCase().replaceAll(RegExp(r'[^a-z0-9 ]+'), '');
    if (key.isEmpty || seen.contains(key)) continue;
    seen.add(key);
    merged.add(q.trim());
    if (merged.length >= _maxQuestionsPerEntity) break;
  }
  return merged.isEmpty ? null : merged;
}

/// Merges one extraction [patch] into [prev] and returns the rows after it and
/// the change to store.
///
/// LM-94: ids are random. A new entity or relation gets a fresh id from
/// [newId]; an entity is the same entity as one already in the notebook when
/// the slug of its name is the same (so "Maya" and "maya" are one row),
/// whatever id that row has. A relation is the same relation when its two
/// ends and its label are the same. The id says nothing about the name, so it
/// can sit in the clear on the server without spelling anyone.
///
/// [readableIds] (the MVP's production setting, see [prepareTurnCommit]) makes
/// an entity's id the slug of its name and a relation's id `source__label__target`,
/// as before LM-94: memory is readable by the server, and `user_entities`
/// merges a person across notebooks by that id.
///
/// [rules] is what the user removed or forgot (see [SuppressionRules]); those
/// entities, and every relation touching them, are skipped so a removal never
/// reappears. The cleaning and the checks that the server's
/// `_commit_apply_turn` used to do run here too, in [applyTurnChange].
///
/// [known] is the user's memory from earlier sessions (LM-130), keyed by its
/// (server, readable) id: an entity the turn reuses from it is declared in
/// this notebook under the same id with its known name, type and description.
/// A relation of [knownRelations] the patch supersedes is declared here (with
/// its ends) as superseded, so the correction reaches the server, which
/// resolves a relation across notebooks.
///
/// A relation that names an end which is neither in the patch nor in the
/// notebook is declared, so commit_notebook does not refuse the whole turn
/// (`invalidChange`: relation endpoint not found): as the earlier-session
/// entity when [known] has it, else (with [readableIds]) as a plain entity
/// under its name's slug. With random ids and no earlier entity there is no
/// row to point at, and the relation is skipped.
({
  JournalState next,
  String entryId,
  ApplyTurnChange change,
  List<AskedQuestion> askedQuestions,
  List<String> suppressedIds,
}) merge(
  JournalState prev,
  String text,
  GraphPatch patch, {
  SuppressionRules rules = const SuppressionRules(),
  Set<String> suppressed = const {},
  NewId newId = newUuid,
  DateTime? now,
  FollowUpContent? followUp,
  AskedQuestionContent? askedQuestion,
  List<AskedQuestion> askedQuestions = const [],
  String? Function(String slug)? userDescription,
  bool readableIds = false,
  Map<String, Entity> known = const {},
  Map<String, Relation> knownRelations = const {},
}) {
  final at = (now ?? DateTime.now()).toUtc();
  final effectiveRules = suppressed.isEmpty
      ? rules
      : SuppressionRules(
          suppressed: {...rules.suppressed, ...suppressed},
          forgotten: rules.forgotten,
        );

  final entities = Map<String, Entity>.from(prev.entities);
  final relations = Map<String, Relation>.from(prev.relations);
  final entryEntityIds = <String>[];
  final entryRelationIds = <String>[];
  final nameToId = <String, String>{};
  final touchedEntityIds = <String>{};
  // Every relation id this merge created, re-asserted, OR superseded: the
  // full set the commit needs to store.
  final touchedRelationIds = <String>{};
  // Entities declared only so a superseded earlier relation has its ends.
  final declaredOnlyIds = <String>[];

  // Earlier-session entities by id and by the slug of their name.
  final knownBySlug = <String, Entity>{};
  for (final e in known.values) {
    knownBySlug.putIfAbsent(_slugOf(e.name), () => e);
  }
  Entity? earlierFor(String slug) => known[slug] ?? knownBySlug[slug];
  bool blocked(Entity e) =>
      effectiveRules.covers(e.id) || effectiveRules.covers(_slugOf(e.name));

  // Same name, same entity: the first row of each name slug.
  final bySlug = <String, String>{};
  for (final e in prev.entities.values) {
    bySlug.putIfAbsent(_slugOf(e.name), () => e.id);
  }
  // Same ends and label, same relation.
  final byTriple = <String, String>{};
  for (final r in prev.relations.values) {
    byTriple.putIfAbsent('${r.source}\u0000${r.label}\u0000${r.target}', () => r.id);
  }

  for (final e in patch.entities) {
    if (e.name.isEmpty) continue;
    final slug = _slugOf(e.name);
    if (effectiveRules.covers(slug)) continue;
    final existingId = bySlug[slug];
    final existing = existingId == null ? null : entities[existingId];
    final String id;
    if (existing != null) {
      id = existing.id;
      entities[id] = existing.copyWith(
        description: e.description?.isNotEmpty == true &&
                existing.descriptionSource != 'user'
            ? e.description
            : existing.description,
        metadata: {...existing.metadata, ...(e.metadata ?? {})},
        mentions: existing.mentions + 1,
        lastSeen: at,
        type: existing.type == EntityType.other ? e.type : existing.type,
        questions: _mergeQuestions(existing.questions, e.questions),
      );
    } else {
      final earlier = earlierFor(slug);
      if (earlier != null && blocked(earlier)) continue;
      // An earlier-session entity keeps its id, so the server merges the two.
      id = earlier != null && !entities.containsKey(earlier.id)
          ? earlier.id
          : (readableIds && slug.isNotEmpty ? slug : newId());
      bySlug[slug] = id;
      entities[id] = Entity(
        id: id,
        name: earlier?.name ?? e.name,
        type: e.type != EntityType.other
            ? e.type
            : (earlier?.type ?? e.type),
        description: e.description?.isNotEmpty == true
            ? e.description
            : earlier?.description,
        metadata: e.metadata ?? {},
        mentions: 1,
        firstSeen: at,
        lastSeen: at,
        questions: _mergeQuestions(null, e.questions),
      );
    }
    nameToId[e.name.toLowerCase()] = id;
    entryEntityIds.add(id);
    touchedEntityIds.add(id);
  }

  final explicitIds = nameToId.values.toSet();

  String? resolve(String name) {
    final byName = nameToId[name.toLowerCase()];
    if (byName != null) return byName;
    final slug = _slugOf(name);
    final id = bySlug[slug];
    if (id != null && entities.containsKey(id)) return id;
    // An end nobody declared: commit_notebook would refuse the whole turn, so
    // declare it, as the earlier-session entity when there is one.
    final earlier = earlierFor(slug);
    if (earlier != null && blocked(earlier)) return null;
    final String newEnd;
    if (earlier != null && !entities.containsKey(earlier.id)) {
      newEnd = earlier.id;
    } else if (readableIds && slug.isNotEmpty) {
      newEnd = slug;
    } else {
      return null;
    }
    entities[newEnd] = Entity(
      id: newEnd,
      name: earlier?.name ?? name.trim(),
      type: earlier?.type ?? EntityType.other,
      description: earlier?.description,
      metadata: const {},
      mentions: 1,
      firstSeen: at,
      lastSeen: at,
    );
    bySlug[slug] = newEnd;
    nameToId[name.toLowerCase()] = newEnd;
    explicitIds.add(newEnd);
    entryEntityIds.add(newEnd);
    touchedEntityIds.add(newEnd);
    return newEnd;
  }

  for (final r in patch.relations) {
    if (effectiveRules.covers(_slugOf(r.source)) ||
        effectiveRules.covers(_slugOf(r.target))) {
      continue;
    }
    final src = resolve(r.source);
    if (src == null) continue;
    final tgt = resolve(r.target);
    if (tgt == null || src == tgt) continue;

    final tripleKey = '$src\u0000${r.label}\u0000$tgt';
    final existingId = byTriple[tripleKey];
    final existing = existingId == null ? null : relations[existingId];
    final String rid;
    if (existing == null) {
      rid = readableIds ? '${src}__${r.label}__$tgt' : newId();
      byTriple[tripleKey] = rid;
      relations[rid] = Relation(
        id: rid,
        source: src,
        target: tgt,
        label: r.label,
        metadata: r.metadata ?? {},
        createdAt: at,
      );
    } else {
      rid = existing.id;
      // Re-asserting a relation clears any supersede on it.
      relations[rid] = Relation(
        id: rid,
        source: existing.source,
        target: existing.target,
        label: existing.label,
        metadata: {...existing.metadata, ...(r.metadata ?? {})},
        createdAt: existing.createdAt,
      );
    }
    entryRelationIds.add(rid);
    touchedRelationIds.add(rid);

    for (final id in [src, tgt]) {
      if (explicitIds.contains(id) || !entities.containsKey(id)) continue;
      final e = entities[id]!;
      entities[id] = e.copyWith(mentions: e.mentions + 1, lastSeen: at);
      touchedEntityIds.add(id);
      if (!entryEntityIds.contains(id)) entryEntityIds.add(id);
    }
  }

  for (final id in patch.supersedes) {
    final r = relations[id];
    if (r == null) {
      // A relation from an earlier session (LM-130): declared here as
      // superseded, with its ends, so the correction reaches the server.
      final earlier = knownRelations[id];
      if (earlier == null ||
          effectiveRules.covers(earlier.source) ||
          effectiveRules.covers(earlier.target)) {
        continue;
      }
      final ends = [earlier.source, earlier.target];
      final declared = [for (final end in ends) entities[end] ?? known[end]];
      if (declared.any((e) => e == null || blocked(e))) continue;
      for (var i = 0; i < ends.length; i++) {
        if (entities.containsKey(ends[i])) continue;
        final e = declared[i]!;
        entities[ends[i]] = Entity(
          id: e.id,
          name: e.name,
          type: e.type,
          description: e.description,
          metadata: const {},
          // Declared so the relation has its ends: not a mention, and the
          // earlier first/last seen stay as they were.
          mentions: 0,
          firstSeen: e.firstSeen,
          lastSeen: e.lastSeen,
        );
        declaredOnlyIds.add(ends[i]);
      }
      relations[id] = Relation(
        id: id,
        source: earlier.source,
        target: earlier.target,
        label: earlier.label,
        metadata: const {},
        createdAt: at,
        supersededAt: at,
      );
      touchedRelationIds.add(id);
      continue;
    }
    if (r.supersededAt != null) continue;
    relations[id] = Relation(
      id: r.id,
      source: r.source,
      target: r.target,
      label: r.label,
      metadata: r.metadata,
      createdAt: r.createdAt,
      supersededAt: at,
    );
    touchedRelationIds.add(id);
  }

  final uniqueEntryEntityIds = entryEntityIds.toSet().toList();
  final uniqueEntryRelationIds = entryRelationIds.toSet().toList();

  // The change: full current values for every entity and relation this merge
  // touched (upserts are "changed rows, in full", not field-level diffs).
  final raw = ApplyTurnChange(
    entryText: text,
    entryEntityIds: uniqueEntryEntityIds,
    entryRelationIds: uniqueEntryRelationIds,
    entities: [
      for (final id in uniqueEntryEntityIds) entities[id]!,
      for (final id in touchedEntityIds)
        if (!uniqueEntryEntityIds.contains(id)) entities[id]!,
      for (final id in declaredOnlyIds)
        if (!uniqueEntryEntityIds.contains(id) && !touchedEntityIds.contains(id))
          entities[id]!,
    ],
    relations: [for (final id in touchedRelationIds) relations[id]!],
    followUp: followUp,
    askedQuestion: askedQuestion,
    createdAt: at,
  );

  final applied = applyTurnChange(
    state: prev,
    change: raw,
    rules: effectiveRules,
    askedQuestions: askedQuestions,
    userDescription: userDescription,
    newId: newId,
    now: at,
  );
  return (
    next: applied.next,
    entryId: applied.change.entryId!,
    change: applied.change,
    askedQuestions: applied.askedQuestions,
    suppressedIds: applied.suppressedIds,
  );
}
