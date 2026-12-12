import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/crypto/lumen_crypto.dart';
import 'package:lumen/crypto/src/bytes.dart';
import 'package:lumen/crypto/src/recovery_kdf.dart';
import 'package:lumen/crypto/src/record_cipher.dart';

List<int> hex(String s) => [
      for (var i = 0; i < s.length; i += 2)
        int.parse(s.substring(i, i + 2), radix: 16),
    ];

const _ctx = RecordContext(
  userId: 'u-1',
  notebookId: 'nb-1',
  table: 'entries',
  rowId: 'row-1',
  fieldSet: 'entry',
);

void main() {
  group('known-answer tests for the primitives', () {
    test('HKDF-SHA256, RFC 5869 test case 1 (first 32 bytes)', () async {
      final okm = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
        secretKey: SecretKey(List.filled(22, 0x0b)),
        nonce: hex('000102030405060708090a0b0c'),
        info: hex('f0f1f2f3f4f5f6f7f8f9'),
      );
      expect(
          await okm.extractBytes(),
          hex('3cb25f25faacd57a90434f64d0362f2a'
              '2d2d0a90cf1a5a4c5db02d56ecc4c5bf'));
    });

    test('Argon2id, RFC 9106 section 5.3 test vector', () async {
      final key = await const DartArgon2id(
        memory: 32,
        iterations: 3,
        parallelism: 4,
        hashLength: 32,
      ).deriveKey(
        secretKey: SecretKey(List.filled(32, 0x01)),
        nonce: List.filled(16, 0x02),
        optionalSecret: List.filled(8, 0x03),
        associatedData: List.filled(12, 0x04),
      );
      expect(
          await key.extractBytes(),
          hex('0d640df58d78766c08c037a34a8b53c9'
              'd01ef0452d75b65eb52520e96b01e659'));
    });
  });

  group('record encryption', () {
    final key = secureRandomBytes(32);
    final keyId = KeyId.random();
    final text = utf8.encode('Dinner with Maya went better than I feared.');

    test('round trip', () async {
      final sealed = await sealRecord(
          key: key, keyId: keyId, plaintext: text, context: _ctx);
      expect(sealed[0], kEnvelopeVersion);
      expect(envelopeKeyId(sealed), keyId);
      final clear = await openRecord(key: key, envelope: sealed, context: _ctx);
      expect(clear, text);
    });

    test('empty and block-edge plaintexts round trip; sizes are padded',
        () async {
      for (final n in [0, 1, 251, 252, 253, 255, 256, 1000]) {
        final data = List<int>.generate(n, (i) => i % 251);
        final sealed = await sealRecord(
            key: key, keyId: keyId, plaintext: data, context: _ctx);
        expect((sealed.length - kEnvelopeHeaderLen - 16) % kPadBlock, 0,
            reason: 'n=$n');
        expect(
            await openRecord(key: key, envelope: sealed, context: _ctx), data);
      }
    });

    test('encrypting twice gives different bytes (fresh salt and nonce)',
        () async {
      final a = await sealRecord(
          key: key, keyId: keyId, plaintext: text, context: _ctx);
      final b = await sealRecord(
          key: key, keyId: keyId, plaintext: text, context: _ctx);
      expect(a, isNot(b));
    });

    Future<void> expectFails(Future<Object?> f) => expectLater(
        f,
        throwsA(isA<KeyManagementException>()
            .having((e) => e.failure, 'failure', KeyFailure.decryptionFailed)));

    test('a wrong key fails', () async {
      final sealed = await sealRecord(
          key: key, keyId: keyId, plaintext: text, context: _ctx);
      await expectFails(openRecord(
          key: secureRandomBytes(32), envelope: sealed, context: _ctx));
    });

    test('a flipped bit anywhere fails', () async {
      final sealed = await sealRecord(
          key: key, keyId: keyId, plaintext: text, context: _ctx);
      // version byte, key id, salt, nonce, body, tag
      for (final i in [
        0,
        5,
        20,
        35,
        kEnvelopeHeaderLen + 3,
        sealed.length - 1
      ]) {
        final bad = Uint8List.fromList(sealed)..[i] ^= 0x01;
        await expectFails(openRecord(key: key, envelope: bad, context: _ctx));
      }
    });

    test('truncated and extended ciphertext fail', () async {
      final sealed = await sealRecord(
          key: key, keyId: keyId, plaintext: text, context: _ctx);
      await expectFails(openRecord(
          key: key,
          envelope: sealed.sublist(0, sealed.length - 1),
          context: _ctx));
      await expectFails(
          openRecord(key: key, envelope: [...sealed, 0], context: _ctx));
      await expectFails(
          openRecord(key: key, envelope: [1, 2, 3], context: _ctx));
    });

    test('changed associated data fails, for every bound field', () async {
      final sealed = await sealRecord(
          key: key, keyId: keyId, plaintext: text, context: _ctx);
      final variants = <RecordContext>[
        const RecordContext(
            userId: 'u-2',
            notebookId: 'nb-1',
            table: 'entries',
            rowId: 'row-1',
            fieldSet: 'entry'),
        const RecordContext(
            userId: 'u-1',
            notebookId: 'nb-2',
            table: 'entries',
            rowId: 'row-1',
            fieldSet: 'entry'),
        const RecordContext(
            userId: 'u-1', table: 'entries', rowId: 'row-1', fieldSet: 'entry'),
        const RecordContext(
            userId: 'u-1',
            notebookId: 'nb-1',
            table: 'turns',
            rowId: 'row-1',
            fieldSet: 'entry'),
        const RecordContext(
            userId: 'u-1',
            notebookId: 'nb-1',
            table: 'entries',
            rowId: 'row-2',
            fieldSet: 'entry'),
        const RecordContext(
            userId: 'u-1',
            notebookId: 'nb-1',
            table: 'entries',
            rowId: 'row-1',
            fieldSet: 'card'),
      ];
      for (final v in variants) {
        await expectFails(openRecord(key: key, envelope: sealed, context: v));
      }
    });

    test('field boundaries are unambiguous', () async {
      final a = await sealRecord(
          key: key,
          keyId: keyId,
          plaintext: text,
          context: const RecordContext(
              userId: 'ab',
              table: 'c',
              rowId: 'r',
              fieldSet: 'f',
              notebookId: 'n'));
      await expectFails(openRecord(
          key: key,
          envelope: a,
          context: const RecordContext(
              userId: 'a',
              table: 'bc',
              rowId: 'r',
              fieldSet: 'f',
              notebookId: 'n')));
    });

    test('a changed key id in the header fails', () async {
      final sealed = await sealRecord(
          key: key, keyId: keyId, plaintext: text, context: _ctx);
      final other = KeyId.random();
      final bad = Uint8List.fromList(sealed)..setRange(1, 17, other.bytes);
      await expectFails(openRecord(key: key, envelope: bad, context: _ctx));
    });
  });

  group('recovery KDF', () {
    test(
        'is deterministic for the same phrase and parameters, and differs '
        'for another phrase or salt', () async {
      final params = KdfParams(
          memoryKiB: 8,
          iterations: 1,
          parallelism: 1,
          salt: Uint8List.fromList(List.filled(16, 7)));
      final e1 = List.filled(16, 1);
      final k1 = await deriveRecoveryWrapKey(
          phraseEntropy: e1, params: params, inIsolate: false);
      final k1b = await deriveRecoveryWrapKey(
          phraseEntropy: e1, params: params, inIsolate: true);
      final k2 = await deriveRecoveryWrapKey(
          phraseEntropy: List.filled(16, 2), params: params, inIsolate: false);
      final k3 = await deriveRecoveryWrapKey(
          phraseEntropy: e1,
          params: params.withSalt(Uint8List.fromList(List.filled(16, 8))),
          inIsolate: false);
      expect(k1, k1b);
      expect(k1, isNot(k2));
      expect(k1, isNot(k3));
      expect(k1.length, 32);
    });

    test('the production policy refuses weak and absurd parameters', () {
      KdfParams p(int mem, int it, int par) => KdfParams(
          memoryKiB: mem,
          iterations: it,
          parallelism: par,
          salt: Uint8List(16));
      const policy = KdfPolicy.production;
      policy.check(p(65536, 3, 1));
      policy.check(p(19456, 2, 1));
      for (final bad in [
        p(8, 1, 1),
        p(1 << 22, 3, 1),
        p(65536, 0, 1),
        p(65536, 3, 64)
      ]) {
        expect(() => policy.check(bad), throwsA(isA<KeyManagementException>()));
      }
    });
  });
}
