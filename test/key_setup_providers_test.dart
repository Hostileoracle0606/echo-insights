// MVP item 2, with the real providers: a user who has no keys cannot save a
// conversation; after setup (the real controller, the real upload) the same
// providers seal what they save. Only the key vault (in memory) and the
// network (a fake server) are replaced.
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/crypto/lumen_crypto.dart';
import 'package:lumen/crypto_ui/recovery_entry_controller.dart';
import 'package:lumen/crypto_ui/recovery_setup_controller.dart';
import 'package:lumen/logic/turn_state.dart';
import 'package:lumen/providers/auth_provider.dart';
import 'package:lumen/providers/key_manager_provider.dart';
import 'package:lumen/providers/key_setup_provider.dart';
import 'package:lumen/providers/supabase_provider.dart';
import 'package:lumen/services/key_setup_service.dart';

import 'support/fake_key_backend.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

ConversationTurn _turn() => ConversationTurn(
      turnId: 't1',
      role: Speaker.user,
      text: 'I told my sister Priyanka about the move.',
      createdAt: DateTime.utc(2026, 12, 18, 9).toIso8601String(),
      startedAt: DateTime.utc(2026, 12, 18, 9).toIso8601String(),
      input: TurnInput.voice,
    );

ProviderContainer _container(FakeKeyBackend backend, KeyManager keys) {
  final container = ProviderContainer(overrides: [
    supabaseClientProvider.overrideWithValue(backend.client),
    keyManagerProvider.overrideWithValue(keys),
    authProvider.overrideWith((ref) => Stream.value(const User(
          id: fakeUserId,
          appMetadata: {},
          userMetadata: {},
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
    final backend = FakeKeyBackend();
    final keys = FakeKeyManager();
    final container = _container(backend, keys);
    await container.read(authProvider.future);

    // 1. Before setup: the gate says needsSetup, and a save cannot happen.
    expect(await container.read(keyStatusProvider.future), KeyStatus.needsSetup);
    await expectLater(
        container
            .read(transcriptStoreProvider)
            .save(fakeNotebookId, _turn()),
        throwsA(anything));
    expect(backend.turns, isEmpty);
    expect(backend.bodies.join(), isNot(contains('Priyanka')));

    // 2. The real setup flow: phrase shown, three words confirmed, upload.
    final service = container.read(keySetupServiceProvider);
    final setup = RecoverySetupController(
      keyManager: keys,
      userId: fakeUserId,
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
    await container.read(transcriptStoreProvider).save(fakeNotebookId, _turn());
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
      userId: fakeUserId,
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
