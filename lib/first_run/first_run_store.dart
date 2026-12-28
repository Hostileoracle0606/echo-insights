import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Holds a first conversation that is waiting for an account, so closing the
/// app does not lose it.
abstract interface class FirstRunStore {
  Future<String?> read();
  Future<void> write(String value);
  Future<void> clear();
}

/// In the iOS Keychain: encrypted by the phone, never in a backup restored to
/// another device, and wiped on a fresh install (it is in `lumenKeychainKeys`).
class KeychainFirstRunStore implements FirstRunStore {
  const KeychainFirstRunStore();

  static const key = 'first_run.waiting';
  static const _storage = FlutterSecureStorage(
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.first_unlock_this_device,
    ),
  );

  @override
  Future<String?> read() => _storage.read(key: key);

  @override
  Future<void> write(String value) => _storage.write(key: key, value: value);

  @override
  Future<void> clear() => _storage.delete(key: key);
}
