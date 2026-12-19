// MVP item 2: key setup before the first conversation. FakeKeyManager is the
// real key logic over an in-memory vault; the fake server answers the key RPCs
// and the key_bundles read the way the database does.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/crypto/lumen_crypto.dart';
import 'package:lumen/services/key_setup_service.dart';

const _user = 'user-1';

class _Server {
  Map<String, dynamic>? bundleRow;
  final calls = <String>[];
  final suppressionKeys = <Map<String, dynamic>>[];
  Map<String, dynamic> plaintext = {
    'notebooks': 0,
    'journal_entries': 0,
    'conversation_turns': 0,
    'follow_ups': 0,
    'asked_questions': 0,
    'session_cards': 0,
    'session_briefs': 0,
    'conversation_state': 0,
  };

  Future<Object?> rpc(String fn, [Map<String, dynamic>? p]) async {
    calls.add(fn);
    switch (fn) {
      case 'put_key_bundle':
        bundleRow = {
          'wrapped_master': p!['p_wrapped_master'],
          'kdf': p['p_kdf'],
          'mk_version': p['p_mk_version'],
          'check_ct': p['p_check_ct'],
          'encrypted_at': bundleRow?['encrypted_at'],
        };
        return {'status': 'saved'};
      case 'put_wrapped_key':
        suppressionKeys.add(p!);
        return {'status': 'saved'};
      case 'conversation_plaintext_counts':
        return plaintext;
      case 'enable_account_encryption':
        bundleRow!['encrypted_at'] = '2026-12-18T00:00:00Z';
        return {'status': 'encrypted'};
    }
    throw StateError('unexpected rpc $fn');
  }

  Future<Map<String, dynamic>?> read() async => bundleRow;
}

void main() {
  late FakeKeyManager keys;
  late _Server server;
  late KeySetupService service;

  setUp(() {
    keys = FakeKeyManager();
    server = _Server();
    service = KeySetupService(
        keys: keys, rpc: server.rpc, readBundle: server.read, userId: () => _user);
  });

  test('a user with no keys anywhere needs setup', () async {
    expect(await service.status(), KeyStatus.needsSetup);
  });

  test('setup uploads the bundle and the suppression key, then flags the '
      'account encrypted, in that order', () async {
    final account = await keys.createAccountKeys(_user);
    await service.upload(account);
    expect(server.calls,
        ['put_key_bundle', 'put_wrapped_key', 'enable_account_encryption']);
    expect(server.suppressionKeys.single['p_purpose'], 'suppression');
    expect(await service.status(), KeyStatus.ready);
  });

  test('a failed upload leaves the account unflagged (no half setup)',
      () async {
    final account = await keys.createAccountKeys(_user);
    final failing = KeySetupService(
        keys: keys,
        rpc: (fn, [p]) async {
          if (fn == 'put_wrapped_key') throw StateError('offline');
          return server.rpc(fn, p);
        },
        readBundle: server.read,
        userId: () => _user);
    await expectLater(failing.upload(account), throwsA(isA<StateError>()));
    expect(server.bundleRow!['encrypted_at'], isNull);
    // The phone has keys and the bundle is up but the flag is not: the next
    // check finishes the job instead of asking for a new phrase.
    expect(await service.status(), KeyStatus.ready);
    expect(server.bundleRow!['encrypted_at'], isNotNull);
  });

  test('a new phone (bundle on the server, no key here) needs the phrase',
      () async {
    final account = await keys.createAccountKeys(_user);
    await service.upload(account);

    final newPhone = FakeKeyManager();
    final onNewPhone = KeySetupService(
        keys: newPhone, rpc: server.rpc, readBundle: server.read, userId: () => _user);
    expect(await onNewPhone.status(), KeyStatus.needsRestore);

    final bundle = (await onNewPhone.fetchBundle())!;
    await newPhone.restoreFromPhrase(
        userId: _user, phrase: account.phrase, bundle: bundle);
    expect(await onNewPhone.status(), KeyStatus.ready);
  });

  test('the bundle survives the round trip through the server row', () async {
    final account = await keys.createAccountKeys(_user);
    await service.upload(account);
    final back = (await service.fetchBundle())!;
    expect(back.wrappedMaster, account.bundle.wrappedMaster);
    expect(back.mkVersion, account.bundle.mkVersion);
    expect(back.kdf.salt, account.bundle.kdf.salt);
    expect(back.kdf.memoryKiB, account.bundle.kdf.memoryKiB);
    expect(back.checkCiphertext, account.bundle.checkCiphertext);
    expect(jsonEncode(server.bundleRow!['kdf']), isNot(contains('phrase')));
  });

  test('this phone holding a different master key than the server asks for '
      'the phrase', () async {
    final account = await keys.createAccountKeys(_user);
    await service.upload(account);
    // A reinstall that made new keys locally (an older bug path).
    final other = FakeKeyManager();
    await other.createAccountKeys(_user);
    final svc = KeySetupService(
        keys: other, rpc: server.rpc, readBundle: server.read, userId: () => _user);
    expect(await svc.status(), KeyStatus.needsRestore);
  });

  group('a phone whose key store is not readable', () {
    test('a lost wrapping key (restored or wiped phone) needs the phrase',
        () async {
      final account = await keys.createAccountKeys(_user);
      await service.upload(account);
      final vault = InMemoryDeviceKeyVault();
      final phone = FakeKeyManager(vault: vault);
      final restored = KeySetupService(
          keys: phone, rpc: server.rpc, readBundle: server.read, userId: () => _user);
      await phone.restoreFromPhrase(
          userId: _user, phrase: account.phrase, bundle: (await service.fetchBundle())!);
      phone.lock();
      vault.wrappingKeyLost = true;
      expect(await restored.status(), KeyStatus.needsRestore);
    });

    test('a lost wrapping key with no bundle on the server starts setup',
        () async {
      final vault = InMemoryDeviceKeyVault();
      final phone = FakeKeyManager(vault: vault);
      await phone.createAccountKeys(_user);
      phone.lock();
      vault.wrappingKeyLost = true;
      final svc = KeySetupService(
          keys: phone, rpc: server.rpc, readBundle: server.read, userId: () => _user);
      expect(await svc.status(), KeyStatus.needsSetup);
    });

    test('a phone not yet unlocked since restart is told to wait, not restored',
        () async {
      final account = await keys.createAccountKeys(_user);
      await service.upload(account);
      final vault = InMemoryDeviceKeyVault();
      final phone = FakeKeyManager(vault: vault);
      await phone.restoreFromPhrase(
          userId: _user, phrase: account.phrase, bundle: (await service.fetchBundle())!);
      phone.lock();
      vault.lockedBeforeFirstUnlock = true;
      final svc = KeySetupService(
          keys: phone, rpc: server.rpc, readBundle: server.read, userId: () => _user);
      await expectLater(
          svc.status(),
          throwsA(isA<KeyManagementException>()
              .having((e) => e.failure, 'failure', KeyFailure.deviceLocked)));
    });
  });

  group('the privacy claim (accounts with old plaintext rows)', () {
    test('on for a new account: keys here, flagged, nothing left in the clear',
        () async {
      await service.upload(await keys.createAccountKeys(_user));
      expect(await service.conversationsEncrypted(), isTrue);
    });

    test('off for an account that still has old plaintext rows, with counts',
        () async {
      await service.upload(await keys.createAccountKeys(_user));
      server.plaintext = {...server.plaintext, 'journal_entries': 3};
      expect(await service.conversationsEncrypted(), isFalse);
      expect((await service.plaintextCounts())['journal_entries'], 3);
    });

    test('three answers about old rows: none, some, and unknown', () async {
      await service.upload(await keys.createAccountKeys(_user));
      expect(await service.oldRows(), OldRows.none);
      server.plaintext = {...server.plaintext, 'follow_ups': 1};
      expect(await service.oldRows(), OldRows.some);
      final offline = KeySetupService(
          keys: keys,
          rpc: (fn, [p]) async => fn == 'conversation_plaintext_counts'
              ? throw StateError('offline')
              : server.rpc(fn, p),
          readBundle: server.read,
          userId: () => _user);
      expect(await offline.oldRows(), OldRows.unknown,
          reason: 'a failed check is not "no old rows" and not "some"');
    });

    test('off when the keys are missing, and when the check cannot be made',
        () async {
      expect(await service.conversationsEncrypted(), isFalse);
      await service.upload(await keys.createAccountKeys(_user));
      final offline = KeySetupService(
          keys: keys,
          rpc: (fn, [p]) async => fn == 'conversation_plaintext_counts'
              ? throw StateError('offline')
              : server.rpc(fn, p),
          readBundle: server.read,
          userId: () => _user);
      expect(await offline.conversationsEncrypted(), isFalse,
          reason: 'unknown means no claim');
    });
  });
}
