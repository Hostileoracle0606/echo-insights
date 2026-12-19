import '../models/graph_patch.dart';
import '../models/journal_state.dart';
import 'slugify.dart';

/// EC-03: the rows record_memory_facts receives for one committed turn.
///
/// LM-94: entity ids are random, so a fact's entity (a name) is matched to the
/// entity of [state] whose name has the same slug, and the fact lands on that
/// row's id. A fact whose entity is not in [state], or is removed or
/// forgotten ([suppressed], ids or name slugs), gets none.
///
/// The fact tables are still plaintext on the server (LM-129): the attribute
/// and value text are sent as before; only the entity key is an opaque id.
List<Map<String, dynamic>> factRecords(
  GraphPatch patch, {
  required JournalState state,
  Set<String> suppressed = const {},
}) {
  final idBySlug = <String, String>{};
  for (final e in state.entities.values) {
    idBySlug.putIfAbsent(slugify(e.name), () => e.id);
  }
  return [
    for (final fact in patch.facts)
      if (slugify(fact.entity) case final slug when slug.isNotEmpty)
        if (idBySlug[slug] case final id?
            when !suppressed.contains(id) && !suppressed.contains(slug))
          {
            'entityId': id,
            ...(fact.toJson()..remove('entity')),
          },
  ];
}

/// [time] as ISO 8601 with its UTC offset ("2026-11-22T17:23:00-05:00"), so
/// the extraction model resolves "yesterday" on the user's own calendar.
String isoWithOffset(DateTime time) {
  String two(int n) => n.toString().padLeft(2, '0');
  final offset = time.timeZoneOffset;
  final sign = offset.isNegative ? '-' : '+';
  final minutes = offset.inMinutes.abs();
  return '${time.year.toString().padLeft(4, '0')}-${two(time.month)}-${two(time.day)}'
      'T${two(time.hour)}:${two(time.minute)}:${two(time.second)}'
      '$sign${two(minutes ~/ 60)}:${two(minutes % 60)}';
}
