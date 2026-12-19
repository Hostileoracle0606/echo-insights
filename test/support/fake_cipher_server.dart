import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lumen/crypto/lumen_crypto.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// A stand-in for the database's ciphertext store (LM-92 `commit_notebook`,
/// `applyTurnSealed` kind, MVP): the same checks the server makes, and nothing more.
/// It checks each envelope's shape and the key id, the row-count cap, the
/// revision, and the request ledger (by a hash of the exact change). It never
/// decrypts, and it keeps what it was sent so a test can look for plaintext.
///
/// MVP split: entries, follow-ups and asked questions arrive as ciphertext and
/// are stored with `enc_v` 1; entities and relations arrive readable and are
/// stored with `enc_v` 0 and their plaintext columns, as the real tables hold
/// them (the server's search reads these).
class FakeCipherServer {
  FakeCipherServer({this.revision = 0});

  int revision;

  /// `request id -> (hash, result)`, as `notebook_commit_requests`.
  final ledger = <String, ({String hash, Map<String, dynamic> result})>{};

  /// Table name -> row id -> the row as the server holds it (ids, key id,
  /// payload as `\x` hex, timestamps; no text).
  final tables = <String, Map<String, Map<String, dynamic>>>{
    'entities': {},
    'relations': {},
    'journal_entries': {},
    'follow_ups': {},
    'asked_questions': {},
    'conversation_turns': {},
    'conversation_state': {},
    'session_cards': {},
  };

  /// Every request body, raw, in order. A test searches these for plaintext.
  final bodies = <String>[];

  /// How many commit requests reached the server (replays included).
  int commitCalls = 0;

  /// Makes the next commit be applied and then answer with a 502, as a lost
  /// response does.
  bool dropNextResponse = false;

  http.Client get httpClient => MockClient(_handle);

  SupabaseClient get supabase => SupabaseClient(
        'https://example.supabase.co',
        'anon-key',
        authOptions: const AuthClientOptions(autoRefreshToken: false),
        httpClient: httpClient,
      );

  /// What `from(table).select().eq('notebook_id', ...)` returns.
  Future<List<Map<String, dynamic>>> rows(String table, String notebookId) async =>
      [for (final row in tables[table]!.values) Map<String, dynamic>.of(row)];

  static String _hex(Uint8List bytes) =>
      '\\x${bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';

  static Object? _canonical(Object? v) {
    if (v is Map) {
      final keys = v.keys.map((k) => '$k').toList()..sort();
      return {for (final k in keys) k: _canonical(v[k])};
    }
    if (v is List) return [for (final x in v) _canonical(x)];
    return v;
  }

  void _checkEnvelope(Map row) {
    final payload = base64Decode(row['payload'] as String);
    if (payload.length < 45 || payload[0] != 1) {
      throw const FormatException('invalidChange: envelope');
    }
    if (KeyId(payload.sublist(1, 17)).toString() != row['keyId']) {
      throw const FormatException('invalidChange: key id');
    }
  }

  Map<String, dynamic> _commit(Map<String, dynamic> params) {
    final change = (params['p_change'] as Map).cast<String, dynamic>();
    final request = params['p_request_id'] as String;
    final expected = params['p_expected_revision'] as int;
    final hash = jsonEncode(_canonical({'change': change, 'expectedRevision': expected}));
    final seen = ledger[request];
    if (seen != null) {
      return seen.hash == hash
          ? seen.result
          : {'status': 'rejected', 'code': 'requestIdReused'};
    }
    if (expected != revision) {
      return {'status': 'conflict', 'currentRevision': revision};
    }
    if (change['kind'] != 'applyTurnSealed') {
      return {'status': 'rejected', 'code': 'plaintextRefused'};
    }
    try {
      const lists = {
        'entries': 'journal_entries',
        'followUps': 'follow_ups',
        'askedQuestions': 'asked_questions',
      };
      // The entry is one object on the wire; the server treats it as a row.
      final wire = {
        ...change,
        'entries': [change['entry']],
      };
      for (final field in lists.keys) {
        final list = (wire[field] as List?) ?? const [];
        if (list.length > 50) throw const FormatException('invalidChange: rows');
        for (final raw in list) {
          _checkEnvelope(raw as Map);
        }
      }
      for (final id in (change['deleteAskedQuestionIds'] as List?) ?? const []) {
        tables['asked_questions']!.remove(id);
      }
      for (final entry in lists.entries) {
        for (final raw in (wire[entry.key] as List?) ?? const []) {
          final row = (raw as Map).cast<String, dynamic>();
          tables[entry.value]![row['id'] as String] = {
            'id': row['id'],
            'enc_v': 1,
            'key_id': row['keyId'],
            'payload': _hex(base64Decode(row['payload'] as String)),
            for (final k in const ['createdAt', 'firstSeen', 'lastSeen', 'askedAt'])
              if (row[k] != null) k: row[k],
          };
        }
      }
      for (final raw in (change['entities'] as List?) ?? const []) {
        final e = (raw as Map).cast<String, dynamic>();
        tables['entities']![e['id'] as String] = {
          'id': e['id'],
          'enc_v': 0,
          'name': e['name'],
          'type': e['type'],
          'description': e['description'],
          'description_source': e['descriptionSource'] ?? 'extracted',
          'metadata': e['metadata'] ?? {},
          'mentions': e['mentions'] ?? 1,
          'first_seen': e['firstSeen'],
          'last_seen': e['lastSeen'],
          'questions': e['questions'],
        };
      }
      for (final raw in (change['relations'] as List?) ?? const []) {
        final r = (raw as Map).cast<String, dynamic>();
        tables['relations']![r['id'] as String] = {
          'id': r['id'],
          'enc_v': 0,
          'source_id': r['source'],
          'target_id': r['target'],
          'label': r['label'],
          'metadata': r['metadata'] ?? {},
          'created_at': r['createdAt'],
          'superseded_at': r['supersededAt'],
        };
      }
    } on FormatException {
      return {'status': 'rejected', 'code': 'invalidChange'};
    }
    revision += 1;
    final result = {
      'kind': 'applyTurnSealed',
      'status': 'committed',
      'requestId': request,
      'revision': revision,
    };
    ledger[request] = (hash: hash, result: result);
    return result;
  }

  /// Makes the next rewrite_sealed_rows fail after its first row, as a
  /// database error would (the real one is one transaction).
  bool failNextRewrite = false;

  static const _rewriteTable = {
    'turn': 'conversation_turns',
    'entry': 'journal_entries',
    'follow_up': 'follow_ups',
    'asked_question': 'asked_questions',
    'state': 'conversation_state',
    'card': 'session_cards',
  };

  /// rewrite_sealed_rows as the database does it: every row's `expect` is
  /// checked against what is stored, and nothing is changed unless all pass.
  http.Response _rewrite(http.Request request) {
    final rows = ((jsonDecode(request.body) as Map)['p_rows'] as List)
        .cast<Map<String, dynamic>>();
    final updates = <Map<String, dynamic>, Map<String, dynamic>>{};
    final deletes = <String, String>{};
    for (final r in rows) {
      if (r['kind'] == 'brief_delete') continue;
      final isDelete = (r['kind'] as String).endsWith('_delete');
      final base = (r['kind'] as String).replaceAll('_delete', '');
      final table = tables.putIfAbsent(_rewriteTable[base]!, () => {});
      final key = r['id'] as String;
      final stored = table[key];
      final hash = stored == null
          ? null
          : sha256hex(byteaBytes(stored['payload'] as String));
      if (stored == null || hash != r['expect']) {
        return http.Response('{"code":"40001","message":"stale"}', 409,
            request: request);
      }
      if (isDelete) {
        deletes['${_rewriteTable[base]}/$key'] = key;
      } else {
        updates[stored] = r;
      }
    }
    if (failNextRewrite) {
      failNextRewrite = false;
      return http.Response('{"code":"22023"}', 400, request: request);
    }
    for (final e in deletes.entries) {
      tables[e.key.split('/').first]!.remove(e.value);
    }
    for (final e in updates.entries) {
      e.key['payload'] = '\\x${base64Decode(e.value['payload'] as String).map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';
      e.key['key_id'] = e.value['keyId'];
      if (e.value['entityIds'] != null) e.key['entity_ids'] = e.value['entityIds'];
      if (e.value['relationIds'] != null) e.key['relation_ids'] = e.value['relationIds'];
    }
    return http.Response(jsonEncode({'rewritten': rows.length}), 200,
        request: request, headers: {'content-type': 'application/json'});
  }

  static Uint8List byteaBytes(String hex) {
    final h = hex.substring(2);
    return Uint8List.fromList(
        [for (var i = 0; i < h.length; i += 2) int.parse(h.substring(i, i + 2), radix: 16)]);
  }

  static String sha256hex(List<int> bytes) => sha256.convert(bytes).toString();

  Future<http.Response> _handle(http.Request request) async {
    bodies.add(request.body);
    final path = request.url.path;
    if (path.endsWith('/rpc/commit_notebook')) {
      commitCalls += 1;
      final result = _commit(jsonDecode(request.body) as Map<String, dynamic>);
      if (dropNextResponse) {
        dropNextResponse = false;
        return http.Response('bad gateway', 502, request: request);
      }
      return http.Response(jsonEncode(result), 200,
          request: request, headers: {'content-type': 'application/json'});
    }
    if (path.endsWith('/rpc/rewrite_sealed_rows')) {
      return _rewrite(request);
    }
    if (path.endsWith('/rpc/save_conversation_state_enc')) {
      final p = jsonDecode(request.body) as Map<String, dynamic>;
      tables['conversation_state']![p['p_notebook_id'] as String] = {
        'notebook_id': p['p_notebook_id'],
        'enc_v': 1,
        'state': <String, dynamic>{},
        'key_id': p['p_key_id'],
        'payload': p['p_payload'],
      };
      return http.Response('null', 200,
          request: request, headers: {'content-type': 'application/json'});
    }
    if (path.endsWith('/rpc/save_conversation_state')) {
      // The plaintext save: an encrypted account's server refuses it.
      return http.Response('{"code":"23514"}', 400, request: request);
    }
    if (path.endsWith('/rest/v1/conversation_state')) {
      return http.Response(
          jsonEncode(tables['conversation_state']!.values.toList()), 200,
          request: request, headers: {'content-type': 'application/json'});
    }
    if (path.endsWith('/rest/v1/conversation_turns')) {
      if (request.method == 'POST') {
        // The turn journal's table, written straight (owner insert policy).
        final decoded = jsonDecode(request.body);
        for (final raw in decoded is List ? decoded : [decoded]) {
          final row = (raw as Map).cast<String, dynamic>();
          // The CHECKs of LM-92: a ciphertext row carries no text.
          if (row['enc_v'] == 1 && row['text'] != '') {
            return http.Response('{"code":"23514"}', 400, request: request);
          }
          tables['conversation_turns']!.putIfAbsent(row['turn_id'] as String, () => row);
        }
        return http.Response('', 201, request: request);
      }
      // The store asks for the newest first.
      final rows = tables['conversation_turns']!.values.toList()
        ..sort((a, b) => '${b['spoken_at']}'.compareTo('${a['spoken_at']}'));
      return http.Response(jsonEncode(rows), 200,
          request: request, headers: {'content-type': 'application/json'});
    }
    return http.Response('{}', 404, request: request);
  }
}
