// Lumen encryption module (LM-90).
// Licence: to be chosen when this folder is open-sourced (LM-108). Until then
// all rights reserved by the Lumen authors. This folder imports nothing from
// the rest of the app, so it can be published on its own.

/// The one public door of the key-management module (LM-90). The rest of the
/// app imports this file and nothing under `src/`.
library;

export 'src/default_key_manager.dart' show DefaultKeyManager;
export 'src/device_key_vault.dart'
    show DeviceKeyVault, SecureEnclaveDeviceKeyVault, InMemoryDeviceKeyVault;
export 'src/errors.dart' show KeyFailure, KeyManagementException;
export 'src/fake_key_manager.dart' show FakeKeyManager;
export 'src/key_manager.dart' show AccountKeys, KeyManager;
export 'src/recovery_kdf.dart' show KdfPolicy;
export 'src/recovery_phrase.dart' show RecoveryPhrase;
export 'src/types.dart'
    show KeyBundle, KeyId, KeyPurpose, KdfParams, RecordContext, WrappedKey;
