// Lumen encryption module (LM-90).
// Licence: to be chosen when this folder is open-sourced (LM-108). Until then
// all rights reserved by the Lumen authors. This folder imports nothing from
// the rest of the app, so it can be published on its own.

import 'package:flutter/services.dart';

import 'bytes.dart';
import 'errors.dart';

/// Where this phone keeps its copy of the account secrets: the master key plus
/// the 16 bytes of phrase entropy (spec section 3, "Wrapped secrets blob").
///
/// On iOS the secrets are sealed to a P-256 key held in the Secure Enclave and
/// stored in the Keychain as `afterFirstUnlockThisDeviceOnly`, never
/// synchronizable (spec 4.1; LM-88, LM-89). Nothing else reads the secrets.
abstract interface class DeviceKeyVault {
  /// False where there is no Secure Enclave (the iOS Simulator).
  Future<bool> isSecureEnclaveAvailable();

  /// Seals and stores [secrets] for [userId], replacing an earlier blob.
  Future<void> save(String userId, Uint8List secrets);

  /// The secrets for [userId], or null when this phone holds none.
  ///
  /// Throws [KeyFailure.deviceLocked] before the first unlock since restart,
  /// and [KeyFailure.deviceKeyLost] if the blob remains but its wrapping key
  /// does not.
  Future<Uint8List?> load(String userId);

  /// Removes the blob for [userId].
  Future<void> delete(String userId);

  /// Removes this phone's wrapping key (account deletion, spec 4.5).
  Future<void> deleteDeviceKey();
}

/// The iOS implementation, over the `lumen/key_vault` channel
/// (ios/Runner/KeyVault.swift).
class SecureEnclaveDeviceKeyVault implements DeviceKeyVault {
  SecureEnclaveDeviceKeyVault([MethodChannel? channel])
      : _channel = channel ?? const MethodChannel('lumen/key_vault');

  final MethodChannel _channel;

  Future<T?> _call<T>(String method, [Map<String, Object?>? args]) async {
    try {
      return await _channel.invokeMethod<T>(method, args);
    } on PlatformException catch (e) {
      // Only the code is read. The platform message is dropped on purpose.
      final status = e.details is int ? e.details as int : null;
      throw KeyManagementException(
        switch (e.code) {
          'locked' => KeyFailure.deviceLocked,
          'no_secure_enclave' => KeyFailure.secureEnclaveUnavailable,
          'key_lost' => KeyFailure.deviceKeyLost,
          _ => KeyFailure.vaultFailure,
        },
        status,
      );
    } on MissingPluginException {
      throw KeyManagementException(KeyFailure.secureEnclaveUnavailable);
    }
  }

  @override
  Future<bool> isSecureEnclaveAvailable() async =>
      (await _call<bool>('isAvailable')) ?? false;

  @override
  Future<void> save(String userId, Uint8List secrets) async {
    await _call<void>('save', {'userId': userId, 'secrets': secrets});
  }

  @override
  Future<Uint8List?> load(String userId) =>
      _call<Uint8List>('load', {'userId': userId});

  @override
  Future<void> delete(String userId) async {
    await _call<void>('delete', {'userId': userId});
  }

  @override
  Future<void> deleteDeviceKey() async {
    await _call<void>('deleteDeviceKey');
  }
}

/// The fake for tests (spec 4.1: the Simulator has no Secure Enclave). It
/// keeps bytes in memory, can simulate the before-first-unlock window, and is
/// a software stand-in only: it gives none of the Secure Enclave's protection.
class InMemoryDeviceKeyVault implements DeviceKeyVault {
  final Map<String, Uint8List> _blobs = {};

  /// True: [load] throws [KeyFailure.deviceLocked], like -25308.
  bool lockedBeforeFirstUnlock = false;

  /// True: simulates a wiped Enclave key with the blob still present.
  bool wrappingKeyLost = false;

  bool secureEnclaveAvailable = true;

  bool hasBlobFor(String userId) => _blobs.containsKey(userId);

  @override
  Future<bool> isSecureEnclaveAvailable() async => secureEnclaveAvailable;

  @override
  Future<void> save(String userId, Uint8List secrets) async {
    _blobs[userId] = Uint8List.fromList(secrets);
    wrappingKeyLost = false;
  }

  @override
  Future<Uint8List?> load(String userId) async {
    final blob = _blobs[userId];
    if (blob == null) return null;
    if (lockedBeforeFirstUnlock) {
      throw KeyManagementException(KeyFailure.deviceLocked, -25308);
    }
    if (wrappingKeyLost) {
      throw KeyManagementException(KeyFailure.deviceKeyLost);
    }
    return Uint8List.fromList(blob);
  }

  @override
  Future<void> delete(String userId) async {
    final blob = _blobs.remove(userId);
    wipe(blob);
  }

  @override
  Future<void> deleteDeviceKey() async {
    wrappingKeyLost = true;
  }
}
