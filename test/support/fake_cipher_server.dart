import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lumen/crypto/lumen_crypto.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// A stand-in for the database's ciphertext store (LM-92 `commit_notebook`,
/// `putEncrypted` kind): the same checks the server makes, and nothing more.
/// It checks each envelope's shape and the key id, the row-count cap, the
/// revision, and the request ledger (by a hash of the exact change). It never
/// decrypts, and it keeps what it was sent so a test can look for plaintext.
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
    if (change['kind'] != 'putEncrypted') {
      return {'status': 'rejected', 'code': 'plaintextRefused'};
    }
    try {
      const lists = {
        'entries': 'journal_entries',
        'entities': 'entities',
        'relations': 'relations',
        'followUps': 'follow_ups',
        'askedQuestions': 'asked_questions',
      };
      for (final field in lists.keys) {
        final list = (change[field] as List?) ?? const [];
        if (list.length > 50) throw const FormatException('invalidChange: rows');
        for (final raw in list) {
          _checkEnvelope(raw as Map);
        }
      }
      for (final id in (change['deleteAskedQuestionIds'] as List?) ?? const []) {
        tables['asked_questions']!.remove(id);
      }
      for (final entry in lists.entries) {
        for (final raw in (change[entry.key] as List?) ?? const []) {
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
    } on FormatException {
      return {'status': 'rejected', 'code': 'invalidChange'};
    }
    revision += 1;
    final result = {
      'kind': 'putEncrypted',
      'status': 'committed',
      'requestId': request,
      'revision': revision,
    };
    ledger[request] = (hash: hash, result: result);
    return result;
  }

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
    return http.Response('{}', 404, request: request);
  }
}
