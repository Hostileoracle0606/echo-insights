import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/services/intro_seen_store.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('intro_seen'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('a missing file is nowhere', () async {
    expect(await FileIntroSeenStore(directoryProvider: () async => dir).read(),
        IntroProgress.none);
  });

  test('what is written is read back, in a file named intro_seen', () async {
    final store = FileIntroSeenStore(directoryProvider: () async => dir);
    for (final progress in [
      IntroProgress.introduction,
      IntroProgress.account,
    ]) {
      await store.write(progress);
      expect(await store.read(), progress);
    }
    expect(File('${dir.path}/intro_seen').existsSync(), isTrue);
  });

  test('a file from an older version means an account', () async {
    File('${dir.path}/intro_seen').writeAsStringSync('1');
    expect(await FileIntroSeenStore(directoryProvider: () async => dir).read(),
        IntroProgress.account);
  });

  test('a directory that cannot be found is nowhere and write completes',
      () async {
    final store = FileIntroSeenStore(
        directoryProvider: () async => throw const FileSystemException('no'));
    expect(await store.read(), IntroProgress.none);
    await store.write(IntroProgress.account);
  });

  test('marking takes effect before the write finishes', () async {
    final gate = Completer<void>();
    final store = _SlowStore(gate.future);
    final seen = IntroSeen(store);
    expect(seen.onlyIntroduction, isFalse);
    final done = seen.markIntroduction();
    expect(seen.onlyIntroduction, isTrue);
    expect(store.written, isFalse);
    gate.complete();
    await done;
    expect(store.written, isTrue);
  });

  test('watching it again never forgets an account', () async {
    final file = FileIntroSeenStore(directoryProvider: () async => dir);
    final seen = IntroSeen(file);
    await seen.markAccount();
    await seen.markIntroduction();
    expect(seen.hadAccount, isTrue);
    expect(await file.read(), IntroProgress.account);
  });

  test('load reads the store, and a throwing store loads as nowhere', () async {
    final file = FileIntroSeenStore(directoryProvider: () async => dir);
    await file.write(IntroProgress.account);
    expect((await IntroSeen.load(file)).hadAccount, isTrue);
    final broken = await IntroSeen.load(_ThrowingStore());
    expect(broken.hadAccount || broken.onlyIntroduction, isFalse);
  });
}

class _SlowStore implements IntroSeenStore {
  _SlowStore(this._gate);
  final Future<void> _gate;
  bool written = false;
  @override
  Future<IntroProgress> read() async => IntroProgress.none;
  @override
  Future<void> write(IntroProgress progress) async {
    await _gate;
    written = true;
  }
}

class _ThrowingStore implements IntroSeenStore {
  @override
  Future<IntroProgress> read() async => throw StateError('x');
  @override
  Future<void> write(IntroProgress progress) async {}
}
