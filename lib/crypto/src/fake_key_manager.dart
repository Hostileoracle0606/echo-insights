// Lumen encryption module (LM-90).
// Licence: to be chosen when this folder is open-sourced (LM-108). Until then
// all rights reserved by the Lumen authors. This folder imports nothing from
// the rest of the app, so it can be published on its own.

import 'dart:math';

import 'default_key_manager.dart';
import 'device_key_vault.dart';
import 'recovery_kdf.dart';

/// A key manager for tests: the real logic over an in-memory vault, with a
/// small, fast Argon2id cost. It is NOT safe for real data: the vault is
/// software, and the KDF is far below the production floor.
class FakeKeyManager extends DefaultKeyManager {
  FakeKeyManager({InMemoryDeviceKeyVault? vault, Random? random})
      : this._(vault ?? InMemoryDeviceKeyVault(), random);

  FakeKeyManager._(this.vault, Random? random)
      : super(
          vault: vault,
          newAccountKdfMemoryKiB: 8,
          newAccountKdfIterations: 1,
          kdfPolicy: KdfPolicy.testOnly,
          kdfInIsolate: false,
          random: random,
        );

  /// The fake phone's key store, to simulate locked, lost and wiped states.
  final InMemoryDeviceKeyVault vault;
}
