// MVP item 2, with the real providers: a user who has no keys cannot save a
// conversation; after setup (the real controller, the real upload) the same
// providers seal what they save. Only the key vault (in memory) and the
// network (a fake server) are replaced.
import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lumen/crypto/lumen_crypto.dart';
import 'package:lumen/crypto_ui/recovery_entry_controller.dart';
import 'package:lumen/crypto_ui/recovery_setup_controller.dart';
import 'package:lumen/logic/turn_state.dart';
import 'package:lumen/providers/auth_provider.dart';
import 'package:lumen/providers/key_manager_provider.dart';
import 'package:lumen/providers/key_setup_provider.dart';
import 'package:lumen/providers/supabase_provider.dart';
import 'package:lumen/services/key_setup_service.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

const _notebook = '8e03b8f4-4f20-4df3-8398-d854adc32b14';
const _userId = '11111111-1111-1111-1111-111111111111';

class _Backend {
  Map<String, dynamic>? bundle;
  final wrappedKeys = <Map<String, dynamic>>[];
  final turns = <Map<String, dynamic>>[];
  final bodies = <String>[];
  final rpcs = <String>[];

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

ConversationTurn _turn() => ConversationTurn(
      turnId: 't1',
      role: Speaker.user,
      text: 'I told my sister Priyanka about the move.',
      createdAt: DateTime.utc(2026, 12, 18, 9).toIso8601String(),
      startedAt: DateTime.utc(2026, 12, 18, 9).toIso8601String(),
      input: TurnInput.voice,
    );

ProviderContainer _container(_Backend backend, KeyManager keys) {
  final container = ProviderContainer(overrides: [
    supabaseClientProvider.overrideWithValue(backend.client),
    keyManagerProvider.overrideWithValue(keys),
    authProvider.overrideWith((ref) => Stream.value(const User(
          id: _userId,
          appMetadata: const {},
          userMetadata: const {},
          aud: 'authenticated',
          createdAt: '2026-12-18T00:00:00Z',
        ))),
  ]);
  addTearDown(container.dispose);
  return container;
}

void main() {
  test('a user with no keys: blocked, then set up, then everything is sealed',
      () async {
    final backend = _Backend();
    final keys = FakeKeyManager();
    final container = _container(backend, keys);
    await container.read(authProvider.future);

    // 1. Before setup: the gate says needsSetup, and a save cannot happen.
    expect(await container.read(keyStatusProvider.future), KeyStatus.needsSetup);
    await expectLater(
        container
            .read(transcriptStoreProvider)
            .save(_notebook, _turn()),
        throwsA(anything));
    expect(backend.turns, isEmpty);
    expect(backend.bodies.join(), isNot(contains('Priyanka')));

    // 2. The real setup flow: phrase shown, three words confirmed, upload.
    final service = container.read(keySetupServiceProvider);
    final setup = RecoverySetupController(
      keyManager: keys,
      userId: _userId,
      onComplete: service.upload,
    );
    await setup.start();
    final words = setup.words;
    setup.continueToConfirm();
    final ok = await setup.submitConfirmation(
        [for (final i in setup.confirmPositions) words[i]]);
    expect(ok, isTrue,
        reason: '${setup.error} ${backend.rpcs} ${backend.bodies.last}');
    expect(backend.rpcs,
        ['put_key_bundle', 'put_wrapped_key', 'enable_account_encryption']);
    expect(await container.read(keyStatusProvider.notifier).refresh(),
        KeyStatus.ready);

    // 3. After setup the same provider saves ciphertext only.
    await container.read(transcriptStoreProvider).save(_notebook, _turn());
    expect(backend.turns.single['enc_v'], 1);
    expect(backend.turns.single['text'], '');
    expect(backend.bodies.join(), isNot(contains('Priyanka')));

    // 4. A second phone: the bundle is on the server, the key is not here.
    final secondPhone = FakeKeyManager();
    final second = _container(backend, secondPhone);
    await second.read(authProvider.future);
    expect(await second.read(keyStatusProvider.future), KeyStatus.needsRestore);
    final entry = RecoveryEntryController(
      keyManager: secondPhone,
      userId: _userId,
      fetchBundle: second.read(keySetupServiceProvider).fetchBundle,
    );
    for (var i = 0; i < words.length; i++) {
      entry.setWord(i, words[i]);
    }
    expect(await entry.submit(), isTrue);
    expect(await second.read(keyStatusProvider.notifier).refresh(),
        KeyStatus.ready);
  });
}
