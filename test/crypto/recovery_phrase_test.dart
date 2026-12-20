import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as pc;
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/crypto/lumen_crypto.dart';
import 'package:lumen/crypto/src/bip39_wordlist.dart';

void main() {
  test('the embedded word list is the BIP-39 English list', () {
    expect(bip39EnglishWords.length, 2048);
    expect(bip39EnglishWords.toSet().length, 2048);
    final digest =
        pc.sha256.convert(utf8.encode('${bip39EnglishWords.join('\n')}\n'));
    expect(digest.toString(),
        '2f5eed53a4727b4bf8880d8f3f199efc90e58503646d9ff8eff3a2ed3b24dbda');
  });

  // The official BIP-39 vectors for 128-bit entropy (trezor/python-mnemonic).
  final vectors = <List<int>, String>{
    List.filled(16, 0x00):
        'abandon abandon abandon abandon abandon abandon abandon abandon '
            'abandon abandon abandon about',
    List.filled(16, 0x7f):
        'legal winner thank year wave sausage worth useful legal winner '
            'thank yellow',
    List.filled(16, 0x80):
        'letter advice cage absurd amount doctor acoustic avoid letter '
            'advice cage above',
    List.filled(16, 0xff): 'zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo wrong',
  };

  test('entropy encodes to the BIP-39 vectors and back', () {
    vectors.forEach((entropy, words) {
      final p = RecoveryPhrase.fromEntropy(entropy);
      expect(p.words.join(' '), words);
      final back = RecoveryPhrase.parse(words);
      expect(back.entropy, Uint8List.fromList(entropy));
    });
  });

  test('a generated phrase round-trips and has 12 words', () {
    final p = RecoveryPhrase.generate();
    expect(p.words.length, 12);
    expect(RecoveryPhrase.parse(p.words.join(' ')).entropy, p.entropy);
  });

  test('parse tolerates case and whitespace', () {
    final p = RecoveryPhrase.fromEntropy(List.filled(16, 0x7f));
    final messy = '  ${p.words.map((w) => w.toUpperCase()).join('   ')} \n';
    expect(RecoveryPhrase.parse(messy).words, p.words);
  });

  test('wrong count, unknown word and bad checksum are all invalidPhrase', () {
    final good = vectors.values.first.split(' ');
    for (final bad in <List<String>>[
      good.sublist(0, 11),
      [...good, 'abandon'],
      [...good.sublist(0, 11), 'notaword'],
      [...good.sublist(0, 11), 'abandon'], // valid words, wrong checksum
    ]) {
      expect(
        () => RecoveryPhrase.fromWords(bad),
        throwsA(isA<KeyManagementException>()
            .having((e) => e.failure, 'failure', KeyFailure.invalidPhrase)),
      );
    }
  });

  test('toString never prints the words', () {
    final p = RecoveryPhrase.generate();
    expect(p.toString(), isNot(contains(p.words.first)));
  });
}
