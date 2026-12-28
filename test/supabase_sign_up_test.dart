// Whether an email sign-up still has to be confirmed: the sign-up screen says
// "Check your email" only then.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart';
import 'package:http/testing.dart';
import 'package:lumen/services/supabase_service.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

const _user = {
  'id': '11111111-1111-1111-1111-111111111111',
  'aud': 'authenticated',
  'app_metadata': <String, dynamic>{},
  'user_metadata': <String, dynamic>{},
  'created_at': '2026-12-21T00:00:00Z',
};

SupabaseService _serverAnswering(Map<String, dynamic> body) {
  final client = SupabaseClient(
    'https://example.supabase.co',
    'anon-key',
    authOptions: const AuthClientOptions(
      autoRefreshToken: false,
      authFlowType: AuthFlowType.implicit,
    ),
    httpClient: MockClient((request) async => Response(jsonEncode(body), 200,
        request: request, headers: {'content-type': 'application/json'})),
  );
  addTearDown(client.dispose);
  return SupabaseService(client);
}

void main() {
  test('a user with no session still has to confirm the address', () async {
    final service = _serverAnswering(_user);

    expect(await service.signUpWithEmail('ada@example.com', 'test-pass-1'),
        isTrue);
  });

  test('a session back means they are signed in', () async {
    final service = _serverAnswering({
      'access_token': 'header.payload.signature',
      'token_type': 'bearer',
      'expires_in': 3600,
      'refresh_token': 'test-refresh',
      'user': _user,
    });

    expect(await service.signUpWithEmail('ada@example.com', 'test-pass-1'),
        isFalse);
  });
}
