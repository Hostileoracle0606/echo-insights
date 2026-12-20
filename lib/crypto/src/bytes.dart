// Lumen encryption module (LM-90).
// Licence: to be chosen when this folder is open-sourced (LM-108). Until then
// all rights reserved by the Lumen authors. This folder imports nothing from
// the rest of the app, so it can be published on its own.

import 'dart:math';
import 'dart:typed_data';

/// Random bytes from the operating system's CSPRNG.
Uint8List secureRandomBytes(int length, [Random? random]) {
  final rng = random ?? Random.secure();
  return Uint8List.fromList(
      List<int>.generate(length, (_) => rng.nextInt(256), growable: false));
}

Uint8List concatBytes(Iterable<List<int>> parts) {
  final out = BytesBuilder(copy: false);
  for (final p in parts) {
    out.add(p);
  }
  return out.takeBytes();
}

/// 4-byte big-endian length, then the bytes. Makes a concatenation of fields
/// unambiguous (a field can't borrow bytes from its neighbour).
Uint8List lengthPrefixed(List<int> field) {
  final header = ByteData(4)..setUint32(0, field.length);
  return concatBytes([header.buffer.asUint8List(), field]);
}

/// Overwrites the bytes. Dart gives no guarantee about copies the VM made
/// elsewhere, so this is best effort, not a promise.
void wipe(Uint8List? bytes) {
  if (bytes != null) {
    bytes.fillRange(0, bytes.length, 0);
  }
}

/// Compares without stopping at the first difference.
bool constantTimeEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}
