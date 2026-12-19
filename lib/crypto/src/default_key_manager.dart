// Lumen encryption module (LM-90).
// Licence: to be chosen when this folder is open-sourced (LM-108). Until then
// all rights reserved by the Lumen authors. This folder imports nothing from
// the rest of the app, so it can be published on its own.

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'bytes.dart';
import 'device_key_vault.dart';
import 'errors.dart';
import 'key_manager.dart';
import 'recovery_kdf.dart';
import 'recovery_phrase.dart';
import 'record_cipher.dart';
import 'types.dart';

const int _mkLen = 32;
const int _blobFormat = 1;
// format(1) + mk_version(4) + master key(32) + phrase entropy(16)
const int _blobLen = 1 + 4 + _mkLen + RecoveryPhrase.entropyBytes;
const String _checkConstant = 'lumen/v1/check';

/// The real key manager. Pure Dart over [DeviceKeyVault]; the only platform
/// part is the vault. Keys live in memory only between [unlock] and [lock].
class DefaultKeyManager implements KeyManager {
  DefaultKeyManager({
    required DeviceKeyVault vault,
    this.newAccountKdfMemoryKiB = KdfParams.recommendedMemoryKiB,
    this.newAccountKdfIterations = KdfParams.recommendedIterations,
    this.kdfPolicy = KdfPolicy.production,
    this.kdfInIsolate = true,
    Random? random,
  })  : _vault = vault,
        _random = random;

  final DeviceKeyVault _vault;
  final Random? _random;

  /// Cost used for a NEW account's bundle. Spec 2.6: 64 MiB / 3 passes; drop
  /// to [KdfParams.fallbackMemoryKiB] / [KdfParams.fallbackIterations] only if
  /// the benchmark on the oldest phone says so.
  final int newAccountKdfMemoryKiB;
  final int newAccountKdfIterations;
  final KdfPolicy kdfPolicy;
  final bool kdfInIsolate;

  String? _userId;
  int _mkVersion = 1;
  Uint8List? _mk;
  Uint8List? _wrapKey;
  Uint8List? _checkKey;
  KeyId? _userDataKeyId;
  final Map<KeyId, Uint8List> _keys = {};

  @override
  bool get isUnlocked => _mk != null;

  @override
  String? get currentUserId => _userId;

  @override
  KeyId get userDataKeyId {
    final id = _userDataKeyId;
    if (id == null) throw KeyManagementException(KeyFailure.keyUnavailable);
    return id;
  }

  // ---- loading and dropping ------------------------------------------------

  Future<void> _install(String userId, int mkVersion, Uint8List mk) async {
    lock();
    _userId = userId;
    _mkVersion = mkVersion;
    _mk = Uint8List.fromList(mk);
    _wrapKey = await hkdf32(ikm: mk, salt: const [], info: 'lumen/v1/key-wrap');
    _checkKey = await hkdf32(ikm: mk, salt: const [], info: _checkConstant);
    final userData =
        await hkdf32(ikm: mk, salt: const [], info: 'lumen/v1/user-data');
    final idBytes = await hkdf32(
        ikm: mk, salt: const [], info: 'lumen/v1/user-data-key-id');
    final id = KeyId(idBytes.sublist(0, 16));
    wipe(idBytes);
    _userDataKeyId = id;
    _keys[id] = userData;
  }

  @override
  Future<bool> unlock(String userId) async {
    if (isUnlocked && _userId == userId) return true;
    final blob = await _vault.load(userId);
    if (blob == null) return false;
    try {
      final (version, mk, _) = _parseBlob(blob);
      try {
        await _install(userId, version, mk);
      } finally {
        wipe(mk);
      }
      return true;
    } finally {
      wipe(blob);
    }
  }

  (int, Uint8List, Uint8List) _parseBlob(Uint8List blob) {
    if (blob.length != _blobLen || blob[0] != _blobFormat) {
      throw KeyManagementException(KeyFailure.invalidInput);
    }
    final version = ByteData.sublistView(blob).getUint32(1);
    final mk = Uint8List.fromList(blob.sublist(5, 5 + _mkLen));
    final entropy = Uint8List.fromList(blob.sublist(5 + _mkLen));
    return (version, mk, entropy);
  }

  Uint8List _makeBlob(int version, Uint8List mk, Uint8List entropy) {
    final v = ByteData(4)..setUint32(0, version);
    return concatBytes([
      [_blobFormat],
      v.buffer.asUint8List(),
      mk,
      entropy,
    ]);
  }

  @override
  void lock() {
    wipe(_mk);
    wipe(_wrapKey);
    wipe(_checkKey);
    for (final k in _keys.values) {
      wipe(k);
    }
    _keys.clear();
    _mk = _wrapKey = _checkKey = null;
    _userDataKeyId = null;
    _userId = null;
  }

  Uint8List get _wrap {
    final k = _wrapKey;
    if (k == null) throw KeyManagementException(KeyFailure.keyUnavailable);
    return k;
  }

  // ---- creating ------------------------------------------------------------

  @override
  Future<AccountKeys> createAccountKeys(String userId) async {
    final phrase = RecoveryPhrase.generate(_random);
    final mk = secureRandomBytes(_mkLen, _random);
    final entropy = phrase.entropy;
    try {
      final params = KdfParams(
        memoryKiB: newAccountKdfMemoryKiB,
        iterations: newAccountKdfIterations,
        parallelism: 1,
        salt: secureRandomBytes(16, _random),
      );
      kdfPolicy.check(params);
      final phraseKey = await deriveRecoveryWrapKey(
        phraseEntropy: entropy,
        params: params,
        inIsolate: kdfInIsolate,
      );
      final Uint8List wrappedMaster;
      try {
        wrappedMaster = await aeadSeal(
          key: phraseKey,
          plaintext: mk,
          aad: wrapAad(
              userId: userId,
              keyId: KeyId.zero,
              purpose: 'master',
              wrappingKeyVersion: 1),
          random: _random,
        );
      } finally {
        wipe(phraseKey);
      }
      // Store this phone's copy first: if the vault fails (no Secure
      // Enclave), nothing has been handed out.
      final blob = _makeBlob(1, mk, entropy);
      try {
        await _vault.save(userId, blob);
      } finally {
        wipe(blob);
      }
      await _install(userId, 1, mk);
      final bundle = KeyBundle(
        wrappedMaster: wrappedMaster,
        kdf: params,
        mkVersion: 1,
        checkCiphertext: await _sealCheck(),
      );
      final suppression = await _newKey(KeyPurpose.suppression);
      return AccountKeys(
          phrase: phrase, bundle: bundle, suppressionKey: suppression);
    } finally {
      wipe(mk);
      wipe(entropy);
    }
  }

  Future<Uint8List> _sealCheck() => aeadSeal(
        key: _checkKey!,
        plaintext: utf8.encode(_checkConstant),
        aad: wrapAad(
            userId: _userId!,
            keyId: KeyId.zero,
            purpose: 'check',
            wrappingKeyVersion: _mkVersion),
        random: _random,
      );

  Future<WrappedKey> _newKey(KeyPurpose purpose, {String? notebookId}) async {
    final key = secureRandomBytes(_mkLen, _random);
    final id = KeyId.random();
    final wrapped = await aeadSeal(
      key: _wrap,
      plaintext: key,
      aad: wrapAad(
          userId: _userId!,
          keyId: id,
          purpose: purpose.name,
          wrappingKeyVersion: _mkVersion),
      random: _random,
    );
    _keys[id] = key;
    return WrappedKey(
      keyId: id,
      purpose: purpose,
      notebookId: notebookId,
      wrapped: wrapped,
      mkVersion: _mkVersion,
    );
  }

  @override
  Future<WrappedKey> createNotebookKey({required String notebookId}) async {
    _requireUnlocked();
    return _newKey(KeyPurpose.notebook, notebookId: notebookId);
  }

  @override
  Future<void> loadWrappedKey(WrappedKey key) async {
    _requireUnlocked();
    if (key.mkVersion != _mkVersion) {
      throw KeyManagementException(KeyFailure.invalidInput);
    }
    final bytes = await aeadOpen(
      key: _wrap,
      sealed: key.wrapped,
      aad: wrapAad(
          userId: _userId!,
          keyId: key.keyId,
          purpose: key.purpose.name,
          wrappingKeyVersion: key.mkVersion),
    );
    if (bytes.length != _mkLen) {
      throw KeyManagementException(KeyFailure.invalidInput);
    }
    wipe(_keys[key.keyId]);
    _keys[key.keyId] = bytes;
  }

  void _requireUnlocked() {
    if (!isUnlocked) throw KeyManagementException(KeyFailure.keyUnavailable);
  }

  // ---- records -------------------------------------------------------------

  void _checkContext(RecordContext context) {
    if (context.userId != _userId) {
      throw KeyManagementException(KeyFailure.invalidInput);
    }
  }

  @override
  Future<Uint8List> encrypt({
    required KeyId keyId,
    required List<int> plaintext,
    required RecordContext context,
  }) async {
    _requireUnlocked();
    _checkContext(context);
    final key = _keys[keyId];
    if (key == null) throw KeyManagementException(KeyFailure.keyUnavailable);
    return sealRecord(
      key: key,
      keyId: keyId,
      plaintext: plaintext,
      context: context,
      random: _random,
    );
  }

  @override
  Future<Uint8List> decrypt({
    required List<int> envelope,
    required RecordContext context,
  }) async {
    _requireUnlocked();
    _checkContext(context);
    final keyId = envelopeKeyId(envelope);
    if (keyId == null) {
      throw KeyManagementException(KeyFailure.decryptionFailed);
    }
    final key = _keys[keyId];
    if (key == null) throw KeyManagementException(KeyFailure.keyUnavailable);
    return openRecord(key: key, envelope: envelope, context: context);
  }

  // ---- phrase --------------------------------------------------------------

  @override
  Future<RecoveryPhrase> recoveryPhrase() async {
    final userId = _userId;
    if (userId == null) throw KeyManagementException(KeyFailure.keyUnavailable);
    final blob = await _vault.load(userId);
    if (blob == null) throw KeyManagementException(KeyFailure.noDeviceKey);
    try {
      final (_, mk, entropy) = _parseBlob(blob);
      wipe(mk);
      try {
        return RecoveryPhrase.fromEntropy(entropy);
      } finally {
        wipe(entropy);
      }
    } finally {
      wipe(blob);
    }
  }

  @override
  Future<void> restoreFromPhrase({
    required String userId,
    required RecoveryPhrase phrase,
    required KeyBundle bundle,
  }) async {
    kdfPolicy.check(bundle.kdf);
    final entropy = phrase.entropy;
    final phraseKey = await deriveRecoveryWrapKey(
      phraseEntropy: entropy,
      params: bundle.kdf,
      inIsolate: kdfInIsolate,
    );
    Uint8List? mk;
    try {
      try {
        mk = await aeadOpen(
          key: phraseKey,
          sealed: bundle.wrappedMaster,
          aad: wrapAad(
              userId: userId,
              keyId: KeyId.zero,
              purpose: 'master',
              wrappingKeyVersion: bundle.mkVersion),
        );
      } on KeyManagementException {
        throw KeyManagementException(KeyFailure.wrongPhrase);
      }
      if (mk.length != _mkLen) {
        throw KeyManagementException(KeyFailure.invalidInput);
      }
      await _install(userId, bundle.mkVersion, mk);
      if (!await bundleMatchesDevice(bundle)) {
        lock();
        throw KeyManagementException(KeyFailure.invalidInput);
      }
      final blob = _makeBlob(bundle.mkVersion, mk, entropy);
      try {
        await _vault.save(userId, blob);
      } finally {
        wipe(blob);
      }
    } finally {
      wipe(phraseKey);
      wipe(mk);
      wipe(entropy);
    }
  }

  @override
  Future<bool> bundleMatchesDevice(KeyBundle bundle) async {
    _requireUnlocked();
    try {
      final clear = await aeadOpen(
        key: _checkKey!,
        sealed: bundle.checkCiphertext,
        aad: wrapAad(
            userId: _userId!,
            keyId: KeyId.zero,
            purpose: 'check',
            wrappingKeyVersion: bundle.mkVersion),
      );
      return constantTimeEquals(clear, utf8.encode(_checkConstant));
    } on KeyManagementException {
      return false;
    }
  }

  @override
  Future<void> removeDeviceKeys(String userId,
      {bool alsoDeviceKey = false}) async {
    lock();
    await _vault.delete(userId);
    if (alsoDeviceKey) await _vault.deleteDeviceKey();
  }
}
