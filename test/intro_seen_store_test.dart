import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/services/intro_seen_store.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('intro_seen'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('a missing file reads false', () async {
    expect(await FileIntroSeenStore(directoryProvider: () async => dir).read(),
        isFalse);
  });

  test('write then read is true, in a file named intro_seen', () async {
    final store = FileIntroSeenStore(directoryProvider: () async => dir);
    await store.write();
    expect(await store.read(), isTrue);
    expect(File('${dir.path}/intro_seen').existsSync(), isTrue);
  });

  test('a directory that cannot be found reads false and write completes',
      () async {
    final store = FileIntroSeenStore(
        directoryProvider: () async => throw const FileSystemException('no'));
    expect(await store.read(), isFalse);
    await store.write();
  });

  test('mark sets value before the write finishes', () async {
    final gate = Completer<void>();
    final store = _SlowStore(gate.future);
    final seen = IntroSeen(store);
    expect(seen.value, isFalse);
    final done = seen.mark();
    expect(seen.value, isTrue);
    expect(store.written, isFalse);
    gate.complete();
    await done;
    expect(store.written, isTrue);
  });

  test('load reads the store, and a throwing store loads as not seen',
      () async {
    final file = FileIntroSeenStore(directoryProvider: () async => dir);
    await file.write();
    expect((await IntroSeen.load(file)).value, isTrue);
    expect((await IntroSeen.load(_ThrowingStore())).value, isFalse);
  });
}

class _SlowStore implements IntroSeenStore {
  _SlowStore(this._gate);
  final Future<void> _gate;
  bool written = false;
  @override
  Future<bool> read() async => false;
  @override
  Future<void> write() async {
    await _gate;
    written = true;
  }
}

class _ThrowingStore implements IntroSeenStore {
  @override
  Future<bool> read() async => throw StateError('x');
  @override
  Future<void> write() async {}
}
