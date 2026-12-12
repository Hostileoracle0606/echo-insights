import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/crypto/lumen_crypto.dart';

const _user = 'user-1';

RecordContext _ctx({String user = _user, String row = 'r1'}) => RecordContext(
    userId: user,
    notebookId: 'nb-1',
    table: 'entries',
    rowId: row,
    fieldSet: 'entry');

Matcher _fails(KeyFailure f) => throwsA(
    isA<KeyManagementException>().having((e) => e.failure, 'failure', f));

void main() {
  late FakeKeyManager keys;
  setUp(() => keys = FakeKeyManager());

  test('creates the account keys and leaves the manager unlocked', () async {
    expect(keys.isUnlocked, isFalse);
    final account = await keys.createAccountKeys(_user);
    expect(keys.isUnlocked, isTrue);
    expect(account.phrase.words.length, 12);
    expect(account.suppressionKey.purpose, KeyPurpose.suppression);
    expect(account.bundle.kdf.algorithm, 'argon2id');
    expect(keys.vault.hasBlobFor(_user), isTrue);
  });

  test('notebook key: round trip with associated data', () async {
    await keys.createAccountKeys(_user);
    final nk = await keys.createNotebookKey(notebookId: 'nb-1');
    final text = utf8.encode('private words');
    final sealed =
        await keys.encrypt(keyId: nk.keyId, plaintext: text, context: _ctx());
    expect(await keys.decrypt(envelope: sealed, context: _ctx()), text);
  });

  test('user-data and suppression keys also work', () async {
    final account = await keys.createAccountKeys(_user);
    for (final id in [keys.userDataKeyId, account.suppressionKey.keyId]) {
      final sealed =
          await keys.encrypt(keyId: id, plaintext: [1, 2, 3], context: _ctx());
      expect(await keys.decrypt(envelope: sealed, context: _ctx()), [1, 2, 3]);
    }
  });

  test('changed associated data and tampered ciphertext fail', () async {
    await keys.createAccountKeys(_user);
    final nk = await keys.createNotebookKey(notebookId: 'nb-1');
    final sealed =
        await keys.encrypt(keyId: nk.keyId, plaintext: [9, 9], context: _ctx());
    await expectLater(keys.decrypt(envelope: sealed, context: _ctx(row: 'r2')),
        _fails(KeyFailure.decryptionFailed));
    final bad = Uint8List.fromList(sealed)..[sealed.length - 20] ^= 1;
    await expectLater(keys.decrypt(envelope: bad, context: _ctx()),
        _fails(KeyFailure.decryptionFailed));
  });

  test('a different key cannot read it (another notebook key)', () async {
    await keys.createAccountKeys(_user);
    final a = await keys.createNotebookKey(notebookId: 'nb-1');
    final b = await keys.createNotebookKey(notebookId: 'nb-2');
    final sealed =
        await keys.encrypt(keyId: a.keyId, plaintext: [5], context: _ctx());
    // Re-label the envelope with key b's id: b's key cannot open a's record.
    final relabelled = Uint8List.fromList(sealed)
      ..setRange(1, 17, b.keyId.bytes);
    await expectLater(keys.decrypt(envelope: relabelled, context: _ctx()),
        _fails(KeyFailure.decryptionFailed));
  });

  test('a context for another user is refused', () async {
    await keys.createAccountKeys(_user);
    final nk = await keys.createNotebookKey(notebookId: 'nb-1');
    await expectLater(
        keys.encrypt(
            keyId: nk.keyId,
            plaintext: [1],
            context: _ctx(user: 'someone-else')),
        _fails(KeyFailure.invalidInput));
  });

  test('unknown key id, and use while locked, are keyUnavailable', () async {
    final account = await keys.createAccountKeys(_user);
    await expectLater(
        keys.encrypt(keyId: KeyId.random(), plaintext: [1], context: _ctx()),
        _fails(KeyFailure.keyUnavailable));
    final sealed = await keys.encrypt(
        keyId: account.suppressionKey.keyId, plaintext: [1], context: _ctx());
    keys.lock();
    expect(keys.isUnlocked, isFalse);
    await expectLater(keys.decrypt(envelope: sealed, context: _ctx()),
        _fails(KeyFailure.keyUnavailable));
  });

  test('a restart: unlock from the device blob gives the same keys', () async {
    await keys.createAccountKeys(_user);
    final nk = await keys.createNotebookKey(notebookId: 'nb-1');
    final sealed =
        await keys.encrypt(keyId: nk.keyId, plaintext: [4, 2], context: _ctx());
    keys.lock();
    expect(await keys.unlock(_user), isTrue);
    // Wrapped keys come back from the server and are unwrapped under the MK.
    await keys.loadWrappedKey(nk);
    expect(await keys.decrypt(envelope: sealed, context: _ctx()), [4, 2]);
  });

  test('before first unlock: deviceLocked, then success after', () async {
    await keys.createAccountKeys(_user);
    keys.lock();
    keys.vault.lockedBeforeFirstUnlock = true;
    await expectLater(keys.unlock(_user), _fails(KeyFailure.deviceLocked));
    keys.vault.lockedBeforeFirstUnlock = false;
    expect(await keys.unlock(_user), isTrue);
  });

  test('no blob: unlock returns false; lost device key: deviceKeyLost',
      () async {
    expect(await keys.unlock(_user), isFalse);
    await keys.createAccountKeys(_user);
    keys.lock();
    keys.vault.wrappingKeyLost = true;
    await expectLater(keys.unlock(_user), _fails(KeyFailure.deviceKeyLost));
  });

  test('a blob for another user is not used', () async {
    await keys.createAccountKeys(_user);
    keys.lock();
    expect(await keys.unlock('user-2'), isFalse);
  });

  test('the phrase restores the same keys on a new phone', () async {
    final first = await keys.createAccountKeys(_user);
    final nk = await keys.createNotebookKey(notebookId: 'nb-1');
    final sealed = await keys.encrypt(
        keyId: nk.keyId, plaintext: utf8.encode('hello'), context: _ctx());
    final suppressed = await keys.encrypt(
        keyId: first.suppressionKey.keyId, plaintext: [7], context: _ctx());

    final newPhone = FakeKeyManager(); // empty vault: a replacement iPhone
    expect(await newPhone.unlock(_user), isFalse);
    final typed = RecoveryPhrase.parse(first.phrase.words.join(' '));
    await newPhone.restoreFromPhrase(
        userId: _user, phrase: typed, bundle: first.bundle);
    expect(newPhone.isUnlocked, isTrue);
    expect(newPhone.vault.hasBlobFor(_user), isTrue);
    await newPhone.loadWrappedKey(nk);
    await newPhone.loadWrappedKey(first.suppressionKey);
    expect(await newPhone.decrypt(envelope: sealed, context: _ctx()),
        utf8.encode('hello'));
    expect(await newPhone.decrypt(envelope: suppressed, context: _ctx()), [7]);
    expect(newPhone.userDataKeyId, keys.userDataKeyId);

    // After a restart, the new phone unlocks from its own blob.
    newPhone.lock();
    expect(await newPhone.unlock(_user), isTrue);
    expect((await newPhone.recoveryPhrase()).words, first.phrase.words);
  });

  test('a wrong phrase is refused as wrongPhrase', () async {
    final first = await keys.createAccountKeys(_user);
    final other = FakeKeyManager();
    await expectLater(
        other.restoreFromPhrase(
            userId: _user,
            phrase: RecoveryPhrase.generate(),
            bundle: first.bundle),
        _fails(KeyFailure.wrongPhrase));
    expect(other.isUnlocked, isFalse);
    expect(other.vault.hasBlobFor(_user), isFalse);
  });

  test('a bundle used for another user id is refused', () async {
    final first = await keys.createAccountKeys(_user);
    final other = FakeKeyManager();
    await expectLater(
        other.restoreFromPhrase(
            userId: 'user-2', phrase: first.phrase, bundle: first.bundle),
        _fails(KeyFailure.wrongPhrase));
  });

  test('bundle parameters outside policy are refused before any work',
      () async {
    final first = await keys.createAccountKeys(_user);
    final hostile = KeyBundle(
      wrappedMaster: first.bundle.wrappedMaster,
      kdf: KdfParams(
          memoryKiB: 4 * 1024 * 1024,
          iterations: 3,
          parallelism: 1,
          salt: first.bundle.kdf.salt),
      mkVersion: 1,
      checkCiphertext: first.bundle.checkCiphertext,
    );
    await expectLater(
        FakeKeyManager().restoreFromPhrase(
            userId: _user, phrase: first.phrase, bundle: hostile),
        _fails(KeyFailure.invalidInput));
  });

  test('the production manager refuses the test-sized parameters', () async {
    final first = await keys.createAccountKeys(_user);
    final prod =
        DefaultKeyManager(vault: InMemoryDeviceKeyVault(), kdfInIsolate: false);
    await expectLater(
        prod.restoreFromPhrase(
            userId: _user, phrase: first.phrase, bundle: first.bundle),
        _fails(KeyFailure.invalidInput));
  });

  test('bundleMatchesDevice tells a rotated master key apart', () async {
    final first = await keys.createAccountKeys(_user);
    expect(await keys.bundleMatchesDevice(first.bundle), isTrue);
    final other = FakeKeyManager();
    final second = await other.createAccountKeys(_user);
    expect(await keys.bundleMatchesDevice(second.bundle), isFalse);
  });

  test('a wrapped key from another user or version does not load', () async {
    await keys.createAccountKeys(_user);
    final nk = await keys.createNotebookKey(notebookId: 'nb-1');
    final stranger = FakeKeyManager();
    await stranger.createAccountKeys(_user);
    await expectLater(
        stranger.loadWrappedKey(nk), _fails(KeyFailure.decryptionFailed));
    await expectLater(
        keys.loadWrappedKey(WrappedKey(
            keyId: nk.keyId,
            purpose: KeyPurpose.suppression, // purpose is in the AAD
            wrapped: nk.wrapped,
            mkVersion: nk.mkVersion)),
        _fails(KeyFailure.decryptionFailed));
    await expectLater(
        keys.loadWrappedKey(WrappedKey(
            keyId: nk.keyId,
            purpose: nk.purpose,
            wrapped: nk.wrapped,
            mkVersion: 2)),
        _fails(KeyFailure.invalidInput));
  });

  test('removeDeviceKeys drops memory and the blob', () async {
    await keys.createAccountKeys(_user);
    await keys.removeDeviceKeys(_user, alsoDeviceKey: true);
    expect(keys.isUnlocked, isFalse);
    expect(keys.vault.hasBlobFor(_user), isFalse);
    expect(await keys.unlock(_user), isFalse);
  });

  test('no Secure Enclave: creating keys fails and hands out nothing',
      () async {
    final vault = _NoEnclaveVault();
    final m = FakeKeyManager(vault: vault);
    await expectLater(m.createAccountKeys(_user),
        _fails(KeyFailure.secureEnclaveUnavailable));
    expect(m.isUnlocked, isFalse);
  });
}

class _NoEnclaveVault extends InMemoryDeviceKeyVault {
  @override
  Future<void> save(String userId, Uint8List secrets) =>
      throw KeyManagementException(KeyFailure.secureEnclaveUnavailable);
}
