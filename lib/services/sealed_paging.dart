import 'package:supabase_flutter/supabase_flutter.dart';

/// Every sealed (`enc_v` 1) row of [table] the signed-in user owns, [columns]
/// (comma-separated, including every key column), read by keyset pagination:
/// ordered by the table's primary key, each page starting after the last key
/// of the one before. Offset paging (`range`) over an unordered query can skip
/// or repeat rows when the table changes between pages, and a Forget that
/// skipped a row would leave the name behind.
///
/// [keys] are the primary-key columns, in order (one or two).
Future<List<Map<String, dynamic>>> readSealedRows(
  SupabaseClient client,
  String table,
  String columns,
  List<String> keys, {
  int pageSize = 500,
  List<String> notebookIds = const [],
}) async {
  assert(keys.isNotEmpty && keys.length <= 2);
  final out = <Map<String, dynamic>>[];
  Map<String, dynamic>? last;
  while (true) {
    var query = client.from(table).select(columns).eq('enc_v', 1);
    if (notebookIds.isNotEmpty) query = query.inFilter('notebook_id', notebookIds);
    final after = last;
    if (after != null) {
      if (keys.length == 1) {
        query = query.gt(keys[0], after[keys[0]] as Object);
      } else {
        final a = keys[0];
        final b = keys[1];
        query = query.or('$a.gt.${after[a]},and($a.eq.${after[a]},$b.gt.${after[b]})');
      }
    }
    final rows = await query
        // ascending: the cursor above is "greater than"; postgrest's default
        // order is descending.
        .order(keys[0], ascending: true)
        .order(keys.length == 2 ? keys[1] : keys[0], ascending: true)
        .limit(pageSize);
    out.addAll([for (final r in rows) Map<String, dynamic>.from(r)]);
    if (rows.length < pageSize) return out;
    last = out.last;
  }
}

/// The primary-key columns of the tables that hold sealed rows.
const sealedTableKeys = <String, List<String>>{
  'conversation_turns': ['notebook_id', 'turn_id'],
  'journal_entries': ['id'],
  'follow_ups': ['id'],
  'asked_questions': ['id'],
  'conversation_state': ['notebook_id'],
  'session_cards': ['notebook_id'],
};
