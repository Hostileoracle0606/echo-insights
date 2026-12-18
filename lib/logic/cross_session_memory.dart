// LM-130: extraction sees the user's memory from earlier sessions.
//
// Each conversation is its own notebook, so the extractor used to see only
// the session it was in, and a person from an earlier session ("Felix
// Navarro") came back as a duplicate with a slightly different name ("Felix").
// [EarlierMemory] is the user's merged graph (get_user_graph), read-only:
// [withEarlierSessions] lays it under the notebook's own state for extraction
// context and retrieval, and merge() uses [EarlierMemory.entities] to declare
// a reused entity with its real name, type and description. Nothing here is
// saved; the notebook's own records win on conflict.
import '../models/entity.dart';
import '../models/journal_state.dart';
import '../models/relation.dart';

class EarlierMemory {
  final Map<String, Entity> entities;
  final Map<String, Relation> relations;

  const EarlierMemory({this.entities = const {}, this.relations = const {}});

  /// The `get_user_graph` answer. Anything malformed is skipped, never thrown.
  factory EarlierMemory.fromJson(dynamic data) {
    if (data is! Map) return const EarlierMemory();
    final epoch = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    final entities = <String, Entity>{};
    final rawEntities = data['entities'];
    if (rawEntities is List) {
      for (final raw in rawEntities) {
        if (raw is! Map) continue;
        final id = raw['id'];
        final name = raw['name'];
        if (id is! String || id.isEmpty || name is! String || name.isEmpty) {
          continue;
        }
        final description = raw['description'];
        final mentions = raw['mentions'];
        entities[id] = Entity(
          id: id,
          name: name,
          type: EntityType.values.asNameMap()[raw['type']] ?? EntityType.other,
          description:
              description is String && description.isNotEmpty ? description : null,
          metadata: const {},
          mentions: mentions is num ? mentions.toInt() : 1,
          firstSeen: _time(raw['firstSeen']) ?? epoch,
          lastSeen: _time(raw['lastSeen']) ?? epoch,
        );
      }
    }
    final relations = <String, Relation>{};
    final rawRelations = data['relations'];
    if (rawRelations is List) {
      for (final raw in rawRelations) {
        if (raw is! Map) continue;
        final id = raw['id'];
        final source = raw['source'];
        final target = raw['target'];
        final label = raw['label'];
        if (id is! String ||
            source is! String ||
            target is! String ||
            label is! String) {
          continue;
        }
        relations[id] = Relation(
          id: id,
          source: source,
          target: target,
          label: label,
          metadata: const {},
          createdAt: epoch,
        );
      }
    }
    return EarlierMemory(entities: entities, relations: relations);
  }

  /// Without [ids] and every relation that touches one of them.
  EarlierMemory without(Set<String> ids) {
    if (ids.isEmpty) return this;
    return EarlierMemory(
      entities: {
        for (final e in entities.values)
          if (!ids.contains(e.id)) e.id: e,
      },
      relations: {
        for (final r in relations.values)
          if (!ids.contains(r.id) &&
              !ids.contains(r.source) &&
              !ids.contains(r.target))
            r.id: r,
      },
    );
  }

  static DateTime? _time(dynamic value) =>
      value is String ? DateTime.tryParse(value) : null;
}

/// [notebook] with [earlier] laid under it: a read-only view for extraction
/// context and retrieval. The notebook's own records win. Ids in [blocked]
/// (forgotten or removed) never come in, and a relation comes in only when
/// both its ends are in the view.
JournalState withEarlierSessions(
  JournalState notebook,
  EarlierMemory? earlier, {
  Set<String> blocked = const {},
}) {
  if (earlier == null || earlier.entities.isEmpty) return notebook;
  final entities = <String, Entity>{
    for (final e in earlier.entities.values)
      if (!blocked.contains(e.id)) e.id: e,
    ...notebook.entities,
  };
  final relations = <String, Relation>{
    for (final r in earlier.relations.values)
      if (entities.containsKey(r.source) && entities.containsKey(r.target))
        r.id: r,
    ...notebook.relations,
  };
  return notebook.copyWith(entities: entities, relations: relations);
}
