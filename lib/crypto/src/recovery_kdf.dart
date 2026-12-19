// Lumen encryption module (LM-90).
// Licence: to be chosen when this folder is open-sourced (LM-108). Until then
// all rights reserved by the Lumen authors. This folder imports nothing from
// the rest of the app, so it can be published on its own.

import 'dart:isolate';
import 'dart:typed_data';

import 'package:cryptography/dart.dart';
import 'package:cryptography/cryptography.dart';

import 'errors.dart';
import 'record_cipher.dart';
import 'types.dart';

/// What parameters a bundle may ask for. A server that returns absurd values
/// must not be able to make the phone run out of memory or time, or push the
/// KDF below the floor.
class KdfPolicy {
  const KdfPolicy({
    this.minMemoryKiB = 19456,
    this.maxMemoryKiB = 262144,
    this.maxIterations = 10,
    this.maxParallelism = 4,
  });

  /// Production: nothing under the 19 MiB fallback, nothing over 256 MiB.
  static const KdfPolicy production = KdfPolicy();

  /// Tests only: lets a small, fast cost through.
  static const KdfPolicy testOnly = KdfPolicy(minMemoryKiB: 8);

  final int minMemoryKiB;
  final int maxMemoryKiB;
  final int maxIterations;
  final int maxParallelism;

  void check(KdfParams p) {
    final ok = p.algorithm == 'argon2id' &&
        p.version == 1 &&
        p.memoryKiB >= minMemoryKiB &&
        p.memoryKiB <= maxMemoryKiB &&
        p.iterations >= 1 &&
        p.iterations <= maxIterations &&
        p.parallelism >= 1 &&
        p.parallelism <= maxParallelism &&
        p.salt.length >= 16;
    if (!ok) throw KeyManagementException(KeyFailure.invalidInput);
  }
}

/// Phrase entropy to the key that wraps the master key (spec 2.6):
/// `HKDF-SHA256(Argon2id(entropy, salt), info = "lumen/v1/recovery-wrap")`.
///
/// Argon2id is pure Dart, so it runs in its own isolate: 64 MiB of work must
/// not freeze the screen. [inIsolate] false is for benchmarks and tests.
Future<Uint8List> deriveRecoveryWrapKey({
  required List<int> phraseEntropy,
  required KdfParams params,
  bool inIsolate = true,
}) async {
  final entropy = List<int>.of(phraseEntropy);
  final salt = List<int>.of(params.salt);
  final memory = params.memoryKiB;
  final iterations = params.iterations;
  final parallelism = params.parallelism;
  final raw = inIsolate
      ? await Isolate.run(
          () => _argon2(entropy, salt, memory, iterations, parallelism))
      : await _argon2(entropy, salt, memory, iterations, parallelism);
  return hkdf32(ikm: raw, salt: const [], info: 'lumen/v1/recovery-wrap');
}

Future<Uint8List> _argon2(List<int> entropy, List<int> salt, int memory,
    int iterations, int parallelism) async {
  final algorithm = DartArgon2id(
    memory: memory,
    iterations: iterations,
    parallelism: parallelism,
    hashLength: 32,
  );
  final key =
      await algorithm.deriveKey(secretKey: SecretKey(entropy), nonce: salt);
  return Uint8List.fromList(await key.extractBytes());
}
