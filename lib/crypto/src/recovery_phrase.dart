// Lumen encryption module (LM-90).
// Licence: to be chosen when this folder is open-sourced (LM-108). Until then
// all rights reserved by the Lumen authors. This folder imports nothing from
// the rest of the app, so it can be published on its own.

import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/dart.dart';

import 'bip39_wordlist.dart';
import 'bytes.dart';
import 'errors.dart';

/// A 12-word recovery phrase: 128 bits of entropy plus a 4-bit checksum, over
/// the BIP-39 English list (spec 2.6). Only the list and the checksum are
/// BIP-39; the key is derived by Argon2id, not by BIP-39's seed function.
class RecoveryPhrase {
  RecoveryPhrase._(this.words, Uint8List entropy) : _entropy = entropy;

  static const int wordCount = 12;
  static const int entropyBytes = 16;

  static final Map<String, int> _index = {
    for (var i = 0; i < bip39EnglishWords.length; i++) bip39EnglishWords[i]: i,
  };

  final List<String> words;
  final Uint8List _entropy;

  /// The 16 raw bytes the phrase encodes. Module-internal: the key manager
  /// feeds them to Argon2id and keeps them in the device blob.
  Uint8List get entropy => Uint8List.fromList(_entropy);

  /// A new phrase from the OS CSPRNG (or the given source, for tests).
  factory RecoveryPhrase.generate([Random? random]) =>
      RecoveryPhrase.fromEntropy(secureRandomBytes(entropyBytes, random));

  factory RecoveryPhrase.fromEntropy(List<int> entropy) {
    if (entropy.length != entropyBytes) {
      throw KeyManagementException(KeyFailure.invalidInput);
    }
    final bytes = Uint8List.fromList(entropy);
    final sum = _checksumNibble(bytes);
    // 128 entropy bits then 4 checksum bits, read 11 at a time.
    var acc = BigInt.zero;
    for (final b in bytes) {
      acc = (acc << 8) | BigInt.from(b);
    }
    acc = (acc << 4) | BigInt.from(sum);
    final mask = BigInt.from(0x7ff);
    final words = <String>[
      for (var i = 0; i < wordCount; i++)
        bip39EnglishWords[((acc >> (11 * (wordCount - 1 - i))) & mask).toInt()],
    ];
    return RecoveryPhrase._(List.unmodifiable(words), bytes);
  }

  /// Parses what the user typed: any case, any whitespace. Throws
  /// [KeyFailure.invalidPhrase] without saying which word was wrong.
  factory RecoveryPhrase.parse(String text) =>
      RecoveryPhrase.fromWords(text.trim().toLowerCase().split(RegExp(r'\s+')));

  factory RecoveryPhrase.fromWords(List<String> input) {
    final words = [for (final w in input) w.trim().toLowerCase()];
    if (words.length != wordCount) {
      throw KeyManagementException(KeyFailure.invalidPhrase);
    }
    var acc = BigInt.zero;
    for (final w in words) {
      final i = _index[w];
      if (i == null) throw KeyManagementException(KeyFailure.invalidPhrase);
      acc = (acc << 11) | BigInt.from(i);
    }
    final sum = (acc & BigInt.from(0xf)).toInt();
    var ent = acc >> 4;
    final bytes = Uint8List(entropyBytes);
    for (var i = entropyBytes - 1; i >= 0; i--) {
      bytes[i] = (ent & BigInt.from(0xff)).toInt();
      ent = ent >> 8;
    }
    if (_checksumNibble(bytes) != sum) {
      throw KeyManagementException(KeyFailure.invalidPhrase);
    }
    return RecoveryPhrase._(List.unmodifiable(words), bytes);
  }

  /// The first 4 bits of SHA-256 of the entropy (BIP-39 checksum, ENT/32).
  static int _checksumNibble(Uint8List entropy) =>
      const DartSha256().hashSync(entropy).bytes[0] >> 4;

  /// Never prints the words.
  @override
  String toString() => 'RecoveryPhrase(redacted)';
}
