// LM-90 step 1: time and memory of the recovery KDF and of record
// encryption. Pure Dart; run on the host:
//
//   dart run tool/crypto_benchmark.dart argon 65536 3   # one KDF config
//   dart run tool/crypto_benchmark.dart argon 19456 2
//   dart run tool/crypto_benchmark.dart notebook         # AES-GCM + HKDF
//
// Each KDF config runs in its own process so `maxRss` is that run's peak.
// On the host AES-GCM is the pure Dart one; on an iPhone
// cryptography_flutter swaps in CryptoKit, so the notebook numbers here are
// an upper bound for that path, not a measurement of it. Prints counts,
// times and sizes only.
// ignore_for_file: avoid_print
import 'dart:io';
import 'dart:typed_data';

import 'package:lumen/crypto/src/bytes.dart';
import 'package:lumen/crypto/src/recovery_kdf.dart';
import 'package:lumen/crypto/src/record_cipher.dart';
import 'package:lumen/crypto/src/types.dart';

String _mib(int bytes) => (bytes / (1024 * 1024)).toStringAsFixed(1);

Future<void> main(List<String> args) async {
  if (args.isNotEmpty && args[0] == 'argon') {
    final mem = int.parse(args[1]);
    final iter = int.parse(args[2]);
    final params = KdfParams(
        memoryKiB: mem,
        iterations: iter,
        parallelism: 1,
        salt: secureRandomBytes(16));
    final entropy = secureRandomBytes(16);
    final baseline = ProcessInfo.currentRss;
    final times = <int>[];
    for (var i = 0; i < 5; i++) {
      final sw = Stopwatch()..start();
      await deriveRecoveryWrapKey(
          phraseEntropy: entropy, params: params, inIsolate: false);
      times.add(sw.elapsedMilliseconds);
    }
    times.sort();
    print('argon2id ${mem ~/ 1024} MiB t=$iter p=1: runs(ms)=$times '
        'median=${times[2]} ms; rss before=${_mib(baseline)} MiB, '
        'peak=${_mib(ProcessInfo.maxRss)} MiB');
    return;
  }

  // An ASSUMED notebook shape (counts only, no real data was read): the
  // size caps in the schema bound each row. 300 turns of 300 bytes, 60
  // entries of 1.2 KB, 200 entities of 400 bytes, 300 relations of 150
  // bytes, one 24 KB card.
  final shapes = <(String, int, int)>[
    ('turn', 300, 300),
    ('entry', 60, 1200),
    ('entity', 200, 400),
    ('relation', 300, 150),
    ('card', 1, 24 * 1024),
  ];
  final key = secureRandomBytes(32);
  final keyId = KeyId.random();
  var rows = 0, plainBytes = 0, sealedBytes = 0;
  final sealedRows = <(RecordContext, Uint8List)>[];
  final baseline = ProcessInfo.currentRss;
  final enc = Stopwatch()..start();
  for (final (name, count, size) in shapes) {
    for (var i = 0; i < count; i++) {
      final ctx = RecordContext(
          userId: 'u', notebookId: 'nb', table: name, rowId: '$i', fieldSet: name);
      final s = await sealRecord(
          key: key, keyId: keyId, plaintext: secureRandomBytes(size), context: ctx);
      sealedRows.add((ctx, s));
      rows++;
      plainBytes += size;
      sealedBytes += s.length;
    }
  }
  final encMs = enc.elapsedMilliseconds;
  final dec = Stopwatch()..start();
  for (final (ctx, s) in sealedRows) {
    await openRecord(key: key, envelope: s, context: ctx);
  }
  final decMs = dec.elapsedMilliseconds;
  print('notebook: $rows rows, ${(plainBytes / 1024).toStringAsFixed(0)} KiB '
      'plain -> ${(sealedBytes / 1024).toStringAsFixed(0)} KiB sealed');
  print('encrypt all: $encMs ms (${(encMs / rows).toStringAsFixed(2)} ms/row), '
      'decrypt all: $decMs ms (${(decMs / rows).toStringAsFixed(2)} ms/row)');
  print('rss before=${_mib(baseline)} MiB, now=${_mib(ProcessInfo.currentRss)} '
      'MiB, peak=${_mib(ProcessInfo.maxRss)} MiB');
}
