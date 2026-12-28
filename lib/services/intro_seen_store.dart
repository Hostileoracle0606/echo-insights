import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

/// How far this install has got: nowhere, through the introduction, or as far
/// as an account.
enum IntroProgress { none, introduction, account }

abstract interface class IntroSeenStore {
  Future<IntroProgress> read();
  Future<void> write(IntroProgress progress);
}

/// A marker file, `intro_seen`, in the app's support directory.
/// Anything in it but `introduction` is an account, as older versions wrote.
/// Unreadable means nowhere (the introduction shows once more); a failed
/// write is swallowed so the app never stops on it.
class FileIntroSeenStore implements IntroSeenStore {
  FileIntroSeenStore({Future<Directory> Function()? directoryProvider})
      : _directoryProvider =
            directoryProvider ?? getApplicationSupportDirectory;

  final Future<Directory> Function() _directoryProvider;

  Future<File> _file() async =>
      File('${(await _directoryProvider()).path}/intro_seen');

  @override
  Future<IntroProgress> read() async {
    try {
      final file = await _file();
      if (!await file.exists()) return IntroProgress.none;
      return await file.readAsString() == IntroProgress.introduction.name
          ? IntroProgress.introduction
          : IntroProgress.account;
    } catch (_) {
      return IntroProgress.none;
    }
  }

  @override
  Future<void> write(IntroProgress progress) async {
    try {
      final file = await _file();
      await file.parent.create(recursive: true);
      await file.writeAsString(progress.name, flush: true);
    } catch (_) {}
  }
}

/// The answer, held in memory for the router. Marking takes effect at once;
/// the write follows.
class IntroSeen {
  IntroSeen(this._store, [this._progress = IntroProgress.none]);

  final IntroSeenStore _store;
  IntroProgress _progress;

  /// The introduction has been seen, and there has been no account yet.
  bool get onlyIntroduction => _progress == IntroProgress.introduction;

  /// Someone has signed in here, or said that they have an account.
  bool get hadAccount => _progress == IntroProgress.account;

  Future<void> markIntroduction() =>
      hadAccount ? Future.value() : _mark(IntroProgress.introduction);

  Future<void> markAccount() => _mark(IntroProgress.account);

  Future<void> _mark(IntroProgress progress) {
    _progress = progress;
    return _store.write(progress);
  }

  static Future<IntroSeen> load(IntroSeenStore store) async {
    var progress = IntroProgress.none;
    try {
      progress = await store.read();
    } catch (_) {}
    return IntroSeen(store, progress);
  }
}

class _NoStore implements IntroSeenStore {
  @override
  Future<IntroProgress> read() async => IntroProgress.account;
  @override
  Future<void> write(IntroProgress progress) async {}
}

/// Past it unless `main()` overrides it, so tests and tools skip the introduction.
final introSeenProvider =
    Provider<IntroSeen>((ref) => IntroSeen(_NoStore(), IntroProgress.account));
