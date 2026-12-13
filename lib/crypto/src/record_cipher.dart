// Lumen encryption module (LM-90).
// Licence: to be chosen when this folder is open-sourced (LM-108). Until then
// all rights reserved by the Lumen authors. This folder imports nothing from
// the rest of the app, so it can be published on its own.

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'bytes.dart';
import 'errors.dart';
import 'types.dart';

/// The envelope format version (spec 2.3). Byte 0 of every record ciphertext.
const int kEnvelopeVersion = 1;

const int _nonceLen = 12;
const int _tagLen = 16;
const int _keyLen = 32;

/// version(1) + key_id(16) + nonce(12) = 29 bytes.
const int kEnvelopeHeaderLen = 1 + 16 + _nonceLen;

/// Bytes added to every record: header plus tag (45). There is no padding and
/// no length frame, so the server sees each record's exact size (decision 1,
/// 2026-12-12).
const int kEnvelopeOverhead = kEnvelopeHeaderLen + _tagLen;

/// Smallest possible envelope: an empty plaintext (45 bytes).
const int kMinEnvelopeLen = kEnvelopeOverhead;

/// Largest plaintext one record may hold.
const int kMaxPlaintextLen = 16 * 1024 * 1024;

Uint8List _utf8(String s) => Uint8List.fromList(utf8.encode(s));

Hkdf _hkdf() => Hkdf(hmac: Hmac.sha256(), outputLength: _keyLen);

/// HKDF-SHA256 to a 32-byte key. Used for every derived key in the module.
Future<Uint8List> hkdf32({
  required List<int> ikm,
  required List<int> salt,
  required String info,
  List<int> infoSuffix = const [],
}) async {
  final key = await _hkdf().deriveKey(
    secretKey: SecretKey(ikm),
    nonce: salt,
    info: [..._utf8(info), ...infoSuffix],
  );
  return Uint8List.fromList(await key.extractBytes());
}

/// Associated data of a record (spec 2.4). Every field is length-prefixed, so
/// no field can be shifted into its neighbour. A clarification of the spec's
/// "||".
Uint8List recordAad(RecordContext c, KeyId keyId) => concatBytes([
      lengthPrefixed(_utf8('lumen/v1')),
      lengthPrefixed(_utf8(c.userId)),
      lengthPrefixed(_utf8(c.notebookId ?? KeyId.zero.toString())),
      lengthPrefixed(_utf8(c.table)),
      lengthPrefixed(_utf8(c.rowId)),
      lengthPrefixed(_utf8(c.fieldSet)),
      lengthPrefixed(keyId.bytes),
      [kEnvelopeVersion],
    ]);

/// Associated data of a wrapped key (spec 2.4, "Key wrapping").
Uint8List wrapAad({
  required String userId,
  required KeyId keyId,
  required String purpose,
  required int wrappingKeyVersion,
}) {
  final v = ByteData(4)..setUint32(0, wrappingKeyVersion);
  return concatBytes([
    lengthPrefixed(_utf8('lumen/v1/wrap')),
    lengthPrefixed(_utf8(userId)),
    lengthPrefixed(keyId.bytes),
    lengthPrefixed(_utf8(purpose)),
    v.buffer.asUint8List(),
  ]);
}

/// Seals one record directly under a notebook, suppression or user-data key
/// (no per-record subkey; decision 2, 2026-12-12) with AES-256-GCM and a fresh
/// random 96-bit nonce.
///
/// Layout: version(1) | key_id(16) | nonce(12) | ciphertext | tag(16). The
/// ciphertext is exactly as long as [plaintext].
///
/// [random] is a test seam only (a fixed nonce for the known-answer vector).
/// Production code passes null, which means the operating system's CSPRNG.
///
/// Nonce limit: with random 96-bit nonces, NIST SP 800-38D says to stay under
/// 2^32 encryptions per key. A journal will not reach that; key rotation
/// (LM-107) starts a new key and resets the count.
Future<Uint8List> sealRecord({
  required List<int> key,
  required KeyId keyId,
  required List<int> plaintext,
  required RecordContext context,
  Random? random,
}) async {
  if (plaintext.length > kMaxPlaintextLen) {
    throw KeyManagementException(KeyFailure.invalidInput);
  }
  final nonce = secureRandomBytes(_nonceLen, random);
  final box = await AesGcm.with256bits().encrypt(
    plaintext,
    secretKey: SecretKey(key),
    nonce: nonce,
    aad: recordAad(context, keyId),
  );
  return concatBytes([
    [kEnvelopeVersion],
    keyId.bytes,
    nonce,
    box.cipherText,
    box.mac.bytes,
  ]);
}

/// The key id named in an envelope, or null if it is not a well-formed one.
KeyId? envelopeKeyId(List<int> envelope) {
  if (envelope.length < kMinEnvelopeLen || envelope[0] != kEnvelopeVersion) {
    return null;
  }
  return KeyId(envelope.sublist(1, 17));
}

/// Opens one record. Every failure (wrong key, changed associated data,
/// altered bytes, malformed envelope) is the same [KeyFailure.decryptionFailed].
Future<Uint8List> openRecord({
  required List<int> key,
  required List<int> envelope,
  required RecordContext context,
}) async {
  final keyId = envelopeKeyId(envelope);
  if (keyId == null) throw KeyManagementException(KeyFailure.decryptionFailed);
  final nonce = envelope.sublist(17, kEnvelopeHeaderLen);
  final body = envelope.sublist(kEnvelopeHeaderLen, envelope.length - _tagLen);
  final tag = envelope.sublist(envelope.length - _tagLen);
  try {
    final clear = await AesGcm.with256bits().decrypt(
      SecretBox(body, nonce: nonce, mac: Mac(tag)),
      secretKey: SecretKey(key),
      aad: recordAad(context, keyId),
    );
    return Uint8List.fromList(clear);
  } catch (_) {
    // Never forward the library's error: keep one fixed message.
    throw KeyManagementException(KeyFailure.decryptionFailed);
  }
}

/// Seals a short secret (a key) with an explicit associated data. Output:
/// version(1) + nonce(12) + ciphertext + tag(16). One random nonce per
/// wrap; wraps are rare, so the random-nonce limit is not in play.
Future<Uint8List> aeadSeal({
  required List<int> key,
  required List<int> plaintext,
  required List<int> aad,
  Random? random,
}) async {
  final nonce = secureRandomBytes(_nonceLen, random);
  final box = await AesGcm.with256bits().encrypt(
    plaintext,
    secretKey: SecretKey(key),
    nonce: nonce,
    aad: aad,
  );
  return concatBytes([
    [kEnvelopeVersion],
    nonce,
    box.cipherText,
    box.mac.bytes,
  ]);
}

Future<Uint8List> aeadOpen({
  required List<int> key,
  required List<int> sealed,
  required List<int> aad,
}) async {
  if (sealed.length < 1 + _nonceLen + _tagLen ||
      sealed[0] != kEnvelopeVersion) {
    throw KeyManagementException(KeyFailure.decryptionFailed);
  }
  try {
    final clear = await AesGcm.with256bits().decrypt(
      SecretBox(
        sealed.sublist(1 + _nonceLen, sealed.length - _tagLen),
        nonce: sealed.sublist(1, 1 + _nonceLen),
        mac: Mac(sealed.sublist(sealed.length - _tagLen)),
      ),
      secretKey: SecretKey(key),
      aad: aad,
    );
    return Uint8List.fromList(clear);
  } catch (_) {
    throw KeyManagementException(KeyFailure.decryptionFailed);
  }
}
