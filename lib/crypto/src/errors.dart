// Lumen encryption module (LM-90).
// Licence: to be chosen when this folder is open-sourced (LM-108). Until then
// all rights reserved by the Lumen authors. This folder imports nothing from
// the rest of the app, so it can be published on its own.

/// Why a key operation failed. The text of every failure is fixed: it never
/// carries key bytes, plaintext, phrase words or a ciphertext.
enum KeyFailure {
  /// The phone has not been unlocked since it restarted. Wait and retry; this
  /// is not a failure of the data (design spec 4.4, -25308).
  deviceLocked,

  /// This phone holds no key for the account. The user needs the recovery
  /// phrase.
  noDeviceKey,

  /// The phone's wrapping key is gone (erased or restored phone) while a blob
  /// remains. The user needs the recovery phrase.
  deviceKeyLost,

  /// No Secure Enclave here (the iOS Simulator, or an unsupported device).
  secureEnclaveUnavailable,

  /// Wrong key, wrong associated data, or altered ciphertext. Deliberately
  /// one answer for all three, so the failure is not an oracle.
  decryptionFailed,

  /// The key named by the data is not loaded on this phone.
  keyUnavailable,

  /// The words are not a valid recovery phrase (count, list or checksum).
  invalidPhrase,

  /// A valid phrase that does not open this account's key bundle.
  wrongPhrase,

  /// The bundle, envelope or parameters are malformed or outside policy.
  invalidInput,

  /// The device key store failed for another reason.
  vaultFailure,
}

/// The one exception type this module throws on purpose.
class KeyManagementException implements Exception {
  KeyManagementException(this.failure, [this.platformCode]);

  final KeyFailure failure;

  /// A numeric platform status (for example an OSStatus), never data.
  final int? platformCode;

  String get message => switch (failure) {
        KeyFailure.deviceLocked =>
          'The device has not been unlocked since it restarted.',
        KeyFailure.noDeviceKey => 'This device holds no key for the account.',
        KeyFailure.deviceKeyLost => 'This device\'s wrapping key is gone.',
        KeyFailure.secureEnclaveUnavailable =>
          'No Secure Enclave is available on this device.',
        KeyFailure.decryptionFailed => 'Decryption failed.',
        KeyFailure.keyUnavailable => 'The key is not loaded.',
        KeyFailure.invalidPhrase => 'The recovery phrase is not valid.',
        KeyFailure.wrongPhrase => 'The recovery phrase does not match.',
        KeyFailure.invalidInput => 'The key data is malformed.',
        KeyFailure.vaultFailure => 'The device key store failed.',
      };

  @override
  String toString() => 'KeyManagementException(${failure.name}'
      '${platformCode == null ? '' : ', status $platformCode'}): $message';
}
