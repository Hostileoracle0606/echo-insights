// Lumen encryption module (LM-90).
// Licence: to be chosen when this folder is open-sourced (LM-108). Until then
// all rights reserved by the Lumen authors. This folder imports nothing from
// the rest of the app, so it can be published on its own.

import 'dart:typed_data';

import 'bytes.dart';

/// Names a key without being key material: 16 random bytes, shown as a uuid.
/// Safe to store, log and send to the server.
class KeyId {
  KeyId(List<int> bytes) : bytes = Uint8List.fromList(bytes) {
    if (bytes.length != 16) {
      throw ArgumentError('A key id is 16 bytes.');
    }
  }

  factory KeyId.random() => KeyId(secureRandomBytes(16));

  factory KeyId.parse(String uuid) {
    final hex = uuid.replaceAll('-', '');
    if (hex.length != 32 || !RegExp(r'^[0-9a-fA-F]+$').hasMatch(hex)) {
      throw ArgumentError('Not a key id.');
    }
    return KeyId([
      for (var i = 0; i < 32; i += 2)
        int.parse(hex.substring(i, i + 2), radix: 16),
    ]);
  }

  /// The all-zero id: names the master-key wrap and user-scoped rows.
  static final KeyId zero = KeyId(List<int>.filled(16, 0));

  final Uint8List bytes;

  @override
  String toString() {
    final h = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}'
        '-${h.substring(16, 20)}-${h.substring(20)}';
  }

  @override
  bool operator ==(Object other) =>
      other is KeyId && constantTimeEquals(bytes, other.bytes);

  @override
  int get hashCode => Object.hashAll(bytes);
}

/// What a wrapped key is for (spec section 3).
enum KeyPurpose { notebook, suppression }

/// A key sealed under the master key. Opaque bytes, safe to upload.
class WrappedKey {
  WrappedKey({
    required this.keyId,
    required this.purpose,
    required this.wrapped,
    required this.mkVersion,
    this.notebookId,
  });

  final KeyId keyId;
  final KeyPurpose purpose;
  final String? notebookId;
  final Uint8List wrapped;
  final int mkVersion;
}

/// Argon2id parameters, stored with the bundle so they can be raised later
/// without breaking old phrases (spec 2.6). Memory is in KiB.
class KdfParams {
  const KdfParams({
    required this.memoryKiB,
    required this.iterations,
    required this.parallelism,
    required this.salt,
    this.algorithm = 'argon2id',
    this.version = 1,
  });

  /// Spec 2.6: 64 MiB, 3 passes, 1 lane.
  static const int recommendedMemoryKiB = 65536;
  static const int recommendedIterations = 3;

  /// Spec 2.6 fallback (OWASP's second option), only if the benchmark says so.
  static const int fallbackMemoryKiB = 19456;
  static const int fallbackIterations = 2;

  final String algorithm;
  final int version;
  final int memoryKiB;
  final int iterations;
  final int parallelism;
  final Uint8List salt;

  KdfParams withSalt(Uint8List newSalt) => KdfParams(
        memoryKiB: memoryKiB,
        iterations: iterations,
        parallelism: parallelism,
        salt: newSalt,
        algorithm: algorithm,
        version: version,
      );
}

/// The per-account bundle the server stores (spec section 3, `key_bundles`).
class KeyBundle {
  KeyBundle({
    required this.wrappedMaster,
    required this.kdf,
    required this.mkVersion,
    required this.checkCiphertext,
  });

  /// The master key sealed under the key the phrase derives.
  final Uint8List wrappedMaster;
  final KdfParams kdf;
  final int mkVersion;

  /// A known constant sealed under a key derived from the master key, so a
  /// device can tell it holds the right master key.
  final Uint8List checkCiphertext;
}

/// What binds a ciphertext to its place (spec 2.4). Rows can't be moved
/// between users, notebooks, rows or payload kinds without failing the tag.
class RecordContext {
  const RecordContext({
    required this.userId,
    required this.table,
    required this.rowId,
    required this.fieldSet,
    this.notebookId,
  });

  final String userId;

  /// Null for user-scoped rows (the brief, the forget list): all-zero uuid.
  final String? notebookId;
  final String table;
  final String rowId;
  final String fieldSet;
}
