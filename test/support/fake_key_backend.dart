import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

const fakeNotebookId = '8e03b8f4-4f20-4df3-8398-d854adc32b14';
const fakeUserId = '11111111-1111-1111-1111-111111111111';

class FakeKeyBackend {
  Map<String, dynamic>? bundle;
  final wrappedKeys = <Map<String, dynamic>>[];
  final turns = <Map<String, dynamic>>[];
  final bodies = <String>[];
  final rpcs = <String>[];

  /// Makes every key_bundles read fail, as a dropped connection does.
  bool failBundleRead = false;

  SupabaseClient get client => SupabaseClient(
        'https://example.supabase.co',
        'anon-key',
        authOptions: const AuthClientOptions(autoRefreshToken: false),
        httpClient: MockClient(_handle),
      );

  http.Response _json(Object? body, {int status = 200, http.Request? r}) =>
      http.Response(jsonEncode(body), status,
          request: r, headers: {'content-type': 'application/json'});

  Future<http.Response> _handle(http.Request r) async {
    bodies.add(r.body);
    final path = r.url.path;
    if (path.contains('/rpc/')) {
      final fn = path.split('/rpc/').last;
      rpcs.add(fn);
      final decoded = r.body.isEmpty ? null : jsonDecode(r.body);
      final p = decoded is Map ? decoded : <String, dynamic>{};
      switch (fn) {
        case 'put_key_bundle':
          bundle = {
            'wrapped_master': p['p_wrapped_master'],
            'kdf': p['p_kdf'],
            'mk_version': p['p_mk_version'],
            'check_ct': p['p_check_ct'],
            'encrypted_at': bundle?['encrypted_at'],
          };
          return _json({'status': 'saved'}, r: r);
        case 'put_wrapped_key':
          wrappedKeys.add(p.cast<String, dynamic>());
          return _json({'status': 'saved'}, r: r);
        case 'enable_account_encryption':
          bundle!['encrypted_at'] = '2026-12-18T00:00:00Z';
          return _json({'status': 'encrypted'}, r: r);
      }
      return _json({'message': 'unexpected rpc $fn'}, status: 404, r: r);
    }
    if (path.endsWith('/rest/v1/key_bundles')) {
      if (failBundleRead) {
        return http.Response('{"message":"down"}', 400, request: r);
      }
      if (bundle == null) return _json(<Object>[], r: r);
      return _json([bundle], r: r);
    }
    if (path.endsWith('/rest/v1/wrapped_keys')) {
      return _json(<Object>[], r: r);
    }
    if (path.endsWith('/rest/v1/conversation_turns') && r.method == 'POST') {
      turns.add((jsonDecode(r.body) as Map).cast<String, dynamic>());
      return http.Response('', 201, request: r);
    }
    return _json({'message': 'unexpected ${r.method} $path'}, status: 404, r: r);
  }
}

