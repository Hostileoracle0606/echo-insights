// Review fix B8: sealed rows are read by keyset pagination in primary-key
// order, so no row is skipped or repeated even if the table changes between
// pages (a Forget that skipped a row would leave the name in it).
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lumen/services/sealed_paging.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// A PostgREST that answers `enc_v=eq.1`, `order=`, `limit=`, `col=gt.V` and
/// `or=(a.gt.A,and(a.eq.A,b.gt.B))` over rows it can change between requests.
class _Table {
  _Table(this.rows);
  List<Map<String, dynamic>> rows;
  void Function(int request)? between;
  int requests = 0;
  final queries = <Map<String, String>>[];

  SupabaseClient get client => SupabaseClient(
        'https://example.supabase.co',
        'anon-key',
        authOptions: const AuthClientOptions(autoRefreshToken: false),
        httpClient: MockClient((r) async {
          requests += 1;
          between?.call(requests);
          final q = r.url.queryParameters;
          queries.add(q);
          var out = rows.where((row) => row['enc_v'] == 1).toList();
          for (final e in q.entries) {
            if (e.value.startsWith('gt.')) {
              out = [for (final row in out) if ('${row[e.key]}'.compareTo(e.value.substring(3)) > 0) row];
            }
          }
          final or = q['or'];
          if (or != null) {
            final m = RegExp(r'^\((\w+)\.gt\.([^,]+),and\(\w+\.eq\.([^,]+),(\w+)\.gt\.([^)]+)\)\)$')
                .firstMatch(or)!;
            final a = m.group(1)!, av = m.group(2)!, b = m.group(4)!, bv = m.group(5)!;
            out = [
              for (final row in out)
                if ('${row[a]}'.compareTo(av) > 0 ||
                    ('${row[a]}' == av && '${row[b]}'.compareTo(bv) > 0))
                  row
            ];
          }
          final order = (q['order'] ?? '').split(',').map((s) => s.split('.')).toList();
          out.sort((x, y) {
            for (final o in order) {
              final d = '${x[o.first]}'.compareTo('${y[o.first]}');
              if (d != 0) return o[1] == 'desc' ? -d : d;
            }
            return 0;
          });
          out = out.take(int.parse(q['limit'] ?? '1000')).toList();
          return http.Response(jsonEncode(out), 200,
              request: r, headers: {'content-type': 'application/json'});
        }),
      );
}

String _id(int i) => i.toString().padLeft(5, '0');

void main() {
  test('every row is returned once, in key order, across pages', () async {
    final table = _Table([
      for (var i = 0; i < 1203; i++) {'id': _id(i), 'enc_v': 1, 'payload': 'x'},
    ]..shuffle());
    final rows = await readSealedRows(table.client, 'journal_entries', 'id, payload', ['id'],
        pageSize: 500);
    expect(rows.map((r) => r['id']), [for (var i = 0; i < 1203; i++) _id(i)]);
    expect(table.queries.every((q) => (q['order'] ?? '').startsWith('id.asc')), isTrue,
        reason: 'always ordered by the key, ascending (the cursor is "greater than")');
  });

  test('a row inserted before the cursor between pages does not make the '
      'next page skip or repeat one', () async {
    final table = _Table([
      for (var i = 10; i < 1010; i++) {'id': _id(i), 'enc_v': 1},
    ]);
    // After page one is served, a new row sorts before everything read so far.
    table.between = (n) {
      if (n == 2) table.rows = [...table.rows, {'id': _id(1), 'enc_v': 1}];
    };
    final rows = await readSealedRows(table.client, 'journal_entries', 'id', ['id'], pageSize: 500);
    final ids = rows.map((r) => r['id'] as String).toList();
    expect(ids.toSet().length, ids.length, reason: 'no repeats');
    expect(ids, containsAll([for (var i = 10; i < 1010; i++) _id(i)]),
        reason: 'nothing that was there is skipped (offset paging would skip one)');
  });

  test('a two-column key (turns) pages by (notebook, turn)', () async {
    final rows = [
      for (var n = 0; n < 3; n++)
        for (var t = 0; t < 400; t++)
          {'notebook_id': 'nb$n', 'turn_id': _id(t), 'enc_v': 1},
    ]..shuffle();
    final table = _Table(rows);
    final got = await readSealedRows(table.client, 'conversation_turns',
        'notebook_id, turn_id', ['notebook_id', 'turn_id'], pageSize: 500);
    expect(got.length, 1200);
    expect({for (final r in got) '${r['notebook_id']}/${r['turn_id']}'}.length, 1200);
  });
}
