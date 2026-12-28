// Whose "Who hears you" answer is used: read again for another account, kept
// through a second auth event for the same one.
import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart';
import 'package:http/testing.dart';
import 'package:lumen/providers/auth_provider.dart';
import 'package:lumen/providers/privacy_screen_provider.dart';
import 'package:lumen/providers/supabase_provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

User _user(String id, {String name = 'Ada'}) => User(
      id: id,
      appMetadata: const {},
      userMetadata: {'name': name},
      aud: 'authenticated',
      createdAt: '2026-12-21T00:00:00Z',
    );

void main() {
  test('the answer is read once per account, not once per auth event',
      () async {
    var reads = 0;
    final client = SupabaseClient('https://example.supabase.co', 'anon-key',
        authOptions: const AuthClientOptions(autoRefreshToken: false),
        httpClient: MockClient((request) async {
      reads++;
      return Response(
          jsonEncode([
            {'privacy_screen_seen_at': null}
          ]),
          200,
          request: request,
          headers: {'content-type': 'application/json'});
    }));
    addTearDown(client.dispose);
    final auth = StreamController<User?>();
    addTearDown(auth.close);
    final container = ProviderContainer(overrides: [
      authProvider.overrideWith((ref) => auth.stream),
      supabaseClientProvider.overrideWithValue(client),
    ]);
    addTearDown(container.dispose);
    container.listen(authProvider, (_, __) {});
    Future<void> signedIn(User user) async {
      auth.add(user);
      await pumpEventQueue();
    }

    await signedIn(_user('a'));
    expect(await container.read(privacyScreenSeenProvider.future), isFalse);
    expect(reads, 1);

    await signedIn(_user('a', name: 'Ada L.'));
    expect(container.read(privacyScreenSeenProvider).isLoading, isFalse);
    expect(reads, 1);

    await signedIn(_user('b'));
    expect(container.read(privacyScreenSeenProvider).isLoading, isTrue);
    expect(await container.read(privacyScreenSeenProvider.future), isFalse);
    expect(reads, 2);
  });
}
