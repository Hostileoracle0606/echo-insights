// Review fixes A1, A3, A4: the key gate does not cache a failed check, tells
// the user, opens the phrase screen on a phone without keys, and the key
// manager is locked when the account changes.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/crypto/lumen_crypto.dart';
import 'package:lumen/crypto_ui/key_gate.dart';
import 'package:lumen/crypto_ui/recovery_entry_screen.dart';
import 'package:lumen/crypto_ui/recovery_setup_screen.dart';
import 'package:lumen/providers/auth_provider.dart';
import 'package:lumen/providers/key_manager_provider.dart';
import 'package:lumen/providers/key_setup_provider.dart';
import 'package:lumen/providers/supabase_provider.dart';
import 'package:lumen/services/key_setup_service.dart';
import 'package:lumen/theme/lumen_theme.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'package:lumen/services/notebook_commit_service.dart';

import 'support/fake_key_backend.dart';
import 'support/sealed_phone.dart';

User _user(String id) => User(
      id: id,
      appMetadata: const {},
      userMetadata: const {},
      aud: 'authenticated',
      createdAt: '2026-12-18T00:00:00Z',
    );

class _Harness {
  _Harness(this.backend, this.keys);

  final FakeKeyBackend backend;
  final FakeKeyManager keys;
  bool? gate;

  Widget app() => ProviderScope(
        overrides: [
          supabaseClientProvider.overrideWithValue(backend.client),
          keyManagerProvider.overrideWithValue(keys),
          authProvider.overrideWith((ref) => Stream.value(_user(fakeUserId))),
        ],
        child: MaterialApp(
          theme: LumenTheme.light(),
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) {
                ref.watch(authProvider); // the signed-in user, as the app has
                return Column(children: [
                TextButton(
                  key: const Key('gate'),
                  onPressed: () async => gate = await ensureKeysReady(context, ref),
                  child: const Text('gate'),
                ),
                TextButton(
                  key: const Key('restore'),
                  onPressed: () => restoreIfNeeded(context, ref),
                  child: const Text('restore'),
                ),
              ]);
              },
            ),
          ),
        ),
      );
}

Future<void> _upload(FakeKeyBackend backend, FakeKeyManager keys) async {
  final account = await keys.createAccountKeys(fakeUserId);
  final client = backend.client;
  await KeySetupService(
          keys: keys,
          rpc: (fn, [p]) => client.rpc(fn, params: p),
          readBundle: () async => null,
          userId: () => fakeUserId)
      .upload(account);
}

void main() {
  testWidgets('a failed key check is not cached: the user is told, and the next '
      'try works without restarting the app', (t) async {
    final h = _Harness(FakeKeyBackend()..failBundleRead = true, FakeKeyManager());
    await t.pumpWidget(h.app());
    await t.pump();

    await t.tap(find.byKey(const Key('gate')));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
    await t.pumpAndSettle();
    expect(h.gate, isFalse);
    expect(find.text("Can't check your keys, try again"), findsOneWidget);

    // The connection comes back: the same providers, no restart.
    h.backend.failBundleRead = false;
    await t.pumpAndSettle(const Duration(seconds: 5));
    await t.tap(find.byKey(const Key('gate')));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
    await t.pumpAndSettle();
    expect(find.byType(RecoverySetupScreen), findsOneWidget,
        reason: 'a user with no keys is taken to setup, not stuck on the error');
  });

  testWidgets('a phone with no key for an account that has a bundle opens the '
      'phrase screen', (t) async {
    final backend = FakeKeyBackend();
    await _upload(backend, FakeKeyManager());
    final h = _Harness(backend, FakeKeyManager());
    await t.pumpWidget(h.app());
    await t.pump();

    await t.tap(find.byKey(const Key('restore')));
    await t.pumpAndSettle();
    expect(find.byType(RecoveryEntryScreen), findsOneWidget);
  });

  testWidgets('nothing opens when this phone already has the keys', (t) async {
    final backend = FakeKeyBackend();
    final keys = FakeKeyManager();
    await _upload(backend, keys);
    final h = _Harness(backend, keys);
    await t.pumpWidget(h.app());
    await t.pump();
    await t.tap(find.byKey(const Key('restore')));
    await t.pumpAndSettle();
    expect(find.byType(RecoveryEntryScreen), findsNothing);
    await t.tap(find.byKey(const Key('gate')));
    await t.pumpAndSettle();
    expect(h.gate, isTrue);
  });

  test('signing out or changing user locks the key manager and clears the '
      'notebook key cache', () async {
    final keys = FakeKeyManager();
    await keys.createAccountKeys(fakeUserId);
    final auth = StreamController<User?>();
    final sealer = await SealedPhone.create();
    await sealer.sealer.sealTurn(
        notebookId: notebookId,
        requestId: 'waiting',
        change: ApplyTurnChange(
            entryText: 'x',
            entryEntityIds: const [],
            entryRelationIds: const [],
            entities: const [],
            relations: const [],
            entryId: 'e',
            createdAt: DateTime.utc(2026, 12, 18)));
    expect(await sealer.sealer.hasPending(notebookId, 'waiting'), isTrue);
    final container = ProviderContainer(overrides: [
      supabaseClientProvider.overrideWithValue(FakeKeyBackend().client),
      keyManagerProvider.overrideWithValue(keys),
      graphSealerProvider.overrideWithValue(sealer.sealer),
      authProvider.overrideWith((ref) => auth.stream),
    ]);
    addTearDown(() {
      container.dispose();
      auth.close();
    });
    container.read(keyLifecycleProvider);
    final directory = container.read(notebookKeyDirectoryProvider);
    auth.add(_user(fakeUserId));
    await container.read(authProvider.future);
    await Future<void>.delayed(Duration.zero);
    expect(keys.isUnlocked, isTrue, reason: 'same user: nothing changes');

    auth.add(_user('22222222-2222-2222-2222-222222222222'));
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(keys.isUnlocked, isFalse, reason: 'another account: locked');
    expect(directory.cachedCount, 0);
    expect(await sealer.sealer.hasPending(notebookId, 'waiting'), isFalse,
        reason: 'sealed changes waiting for an answer belong to the old account');

    await keys.unlock(fakeUserId); // (no-op for a user without keys)
    auth.add(null);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(keys.isUnlocked, isFalse, reason: 'signed out: locked');
  });
}
