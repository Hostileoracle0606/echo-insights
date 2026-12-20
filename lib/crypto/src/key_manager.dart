// Lumen encryption module (LM-90).
// Licence: to be chosen when this folder is open-sourced (LM-108). Until then
// all rights reserved by the Lumen authors. This folder imports nothing from
// the rest of the app, so it can be published on its own.

import 'dart:typed_data';

import 'recovery_phrase.dart';
import 'types.dart';

/// What creating an account's keys hands back. The phrase is shown to the
/// user once (LM-91) and must never be stored or logged by the caller; the
/// bundle and the suppression key are ciphertext, ready to upload.
class AccountKeys {
  AccountKeys({
    required this.phrase,
    required this.bundle,
    required this.suppressionKey,
  });

  final RecoveryPhrase phrase;
  final KeyBundle bundle;
  final WrappedKey suppressionKey;
}

/// The only door to key material. Callers hold [KeyId]s, wrapped keys and
/// ciphertext, never key bytes: there is no method that returns a key.
abstract interface class KeyManager {
  /// True while keys are loaded in memory for [currentUserId].
  bool get isUnlocked;

  String? get currentUserId;

  /// The id of the key derived from the master key for user-scoped data (the
  /// brief, the turn journal). Valid once unlocked.
  KeyId get userDataKeyId;

  /// Loads this phone's keys into memory: one Secure Enclave decrypt. Returns
  /// false when this phone holds no key for [userId] (the user needs the
  /// phrase). Throws [KeyFailure.deviceLocked] before the first unlock since
  /// restart (wait, don't fail) and [KeyFailure.deviceKeyLost] when the
  /// phone's wrapping key is gone.
  Future<bool> unlock(String userId);

  /// Drops every key from memory.
  void lock();

  /// First-time setup: creates the master key and the suppression key and the
  /// phrase, stores this phone's copy, and leaves the manager unlocked.
  Future<AccountKeys> createAccountKeys(String userId);

  /// A new random notebook key, wrapped under the master key and loaded.
  Future<WrappedKey> createNotebookKey({required String notebookId});

  /// Unwraps a key the server returned and loads it.
  Future<void> loadWrappedKey(WrappedKey key);

  /// Seals [plaintext] for one row. [context.userId] must be the unlocked user.
  Future<Uint8List> encrypt({
    required KeyId keyId,
    required List<int> plaintext,
    required RecordContext context,
  });

  /// Opens a sealed row. Wrong key, changed context and altered bytes are one
  /// indistinguishable [KeyFailure.decryptionFailed].
  Future<Uint8List> decrypt({
    required List<int> envelope,
    required RecordContext context,
  });

  /// The phrase again ("Show my recovery phrase", LM-91), from the device blob.
  Future<RecoveryPhrase> recoveryPhrase();

  /// Restores this phone from the phrase and the account's bundle.
  Future<void> restoreFromPhrase({
    required String userId,
    required RecoveryPhrase phrase,
    required KeyBundle bundle,
  });

  /// Whether the master key held here is the one [bundle] was made from.
  Future<bool> bundleMatchesDevice(KeyBundle bundle);

  /// Removes this phone's blob (and, when [alsoDeviceKey], its Secure Enclave
  /// key) and drops memory. For sign-out-and-forget and account deletion.
  Future<void> removeDeviceKeys(String userId, {bool alsoDeviceKey = false});
}
