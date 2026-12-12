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

const int _saltLen = 16;
const int _nonceLen = 12;
const int _tagLen = 16;
const int _keyLen = 32;

/// version(1) + key_id(16) + record_salt(16) + nonce(12).
const int kEnvelopeHeaderLen = 1 + 16 + _saltLen + _nonceLen;

/// Smallest possible record: header, the 4-byte length frame padded to 256
/// bytes, and the tag.
const int kMinEnvelopeLen = kEnvelopeHeaderLen + kPadBlock + _tagLen;

/// Plaintexts are padded to a multiple of this many bytes (spec 2.5; an
/// approval item, so it is one constant).
const int kPadBlock = 256;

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

/// Length frame plus zero padding to a multiple of [kPadBlock].
Uint8List padPlaintext(List<int> plaintext) {
  if (plaintext.length > kMaxPlaintextLen) {
    throw KeyManagementException(KeyFailure.invalidInput);
  }
  final framed = 4 + plaintext.length;
  final total = ((framed + kPadBlock - 1) ~/ kPadBlock) * kPadBlock;
  final out = Uint8List(total);
  ByteData.view(out.buffer).setUint32(0, plaintext.length);
  out.setRange(4, 4 + plaintext.length, plaintext);
  return out;
}

Uint8List unpadPlaintext(List<int> padded) {
  if (padded.length < 4 || padded.length % kPadBlock != 0) {
    throw KeyManagementException(KeyFailure.decryptionFailed);
  }
  final view = ByteData.sublistView(Uint8List.fromList(padded));
  final n = view.getUint32(0);
  if (n > padded.length - 4) {
    throw KeyManagementException(KeyFailure.decryptionFailed);
  }
  return Uint8List.fromList(padded.sublist(4, 4 + n));
}

/// Seals one record under a notebook, suppression or user-data key.
///
/// A fresh record salt gives a fresh record key (spec 2.2), so each key
/// encrypts once. A random nonce is used as well.
Future<Uint8List> sealRecord({
  required List<int> key,
  required KeyId keyId,
  required List<int> plaintext,
  required RecordContext context,
  Random? random,
}) async {
  final salt = secureRandomBytes(_saltLen, random);
  final nonce = secureRandomBytes(_nonceLen, random);
  final recordKey = await hkdf32(
    ikm: key,
    salt: salt,
    info: 'lumen/v1/record',
    infoSuffix: keyId.bytes,
  );
  final padded = padPlaintext(plaintext);
  try {
    final box = await AesGcm.with256bits().encrypt(
      padded,
      secretKey: SecretKey(recordKey),
      nonce: nonce,
      aad: recordAad(context, keyId),
    );
    return concatBytes([
      [kEnvelopeVersion],
      keyId.bytes,
      salt,
      nonce,
      box.cipherText,
      box.mac.bytes,
    ]);
  } finally {
    wipe(recordKey);
    wipe(padded);
  }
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
  final salt = envelope.sublist(17, 17 + _saltLen);
  final nonce = envelope.sublist(17 + _saltLen, kEnvelopeHeaderLen);
  final body = envelope.sublist(kEnvelopeHeaderLen, envelope.length - _tagLen);
  final tag = envelope.sublist(envelope.length - _tagLen);
  final recordKey = await hkdf32(
    ikm: key,
    salt: salt,
    info: 'lumen/v1/record',
    infoSuffix: keyId.bytes,
  );
  try {
    final clear = await AesGcm.with256bits().decrypt(
      SecretBox(body, nonce: nonce, mac: Mac(tag)),
      secretKey: SecretKey(recordKey),
      aad: recordAad(context, keyId),
    );
    return unpadPlaintext(clear);
  } on KeyManagementException {
    rethrow;
  } catch (_) {
    // Never forward the library's error: keep one fixed message.
    throw KeyManagementException(KeyFailure.decryptionFailed);
  } finally {
    wipe(recordKey);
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
