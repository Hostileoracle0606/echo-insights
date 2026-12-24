import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

/// Whether this install has shown the introduction (or the person has
/// already signed in). One bit, no text.
abstract interface class IntroSeenStore {
  Future<bool> read();
  Future<void> write();
}

/// An empty marker file, `intro_seen`, in the app's support directory.
/// Unreadable means not seen (the introduction shows once more); a failed
/// write is swallowed so the app never stops on it.
class FileIntroSeenStore implements IntroSeenStore {
  FileIntroSeenStore({Future<Directory> Function()? directoryProvider})
      : _directoryProvider =
            directoryProvider ?? getApplicationSupportDirectory;

  final Future<Directory> Function() _directoryProvider;

  Future<File> _file() async =>
      File('${(await _directoryProvider()).path}/intro_seen');

  @override
  Future<bool> read() async {
    try {
      return await (await _file()).exists();
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> write() async {
    try {
      final file = await _file();
      await file.parent.create(recursive: true);
      await file.writeAsString('1', flush: true);
    } catch (_) {}
  }
}

/// The answer, held in memory for the router. `mark` takes effect at once;
/// the write follows.
class IntroSeen {
  IntroSeen(this._store, {bool seen = false}) : _seen = seen;

  final IntroSeenStore _store;
  bool _seen;

  bool get value => _seen;

  Future<void> mark() {
    _seen = true;
    return _store.write();
  }

  static Future<IntroSeen> load(IntroSeenStore store) async {
    var seen = false;
    try {
      seen = await store.read();
    } catch (_) {}
    return IntroSeen(store, seen: seen);
  }
}

class _NoStore implements IntroSeenStore {
  @override
  Future<bool> read() async => true;
  @override
  Future<void> write() async {}
}

/// Seen unless `main()` overrides it, so tests and tools skip the introduction.
final introSeenProvider =
    Provider<IntroSeen>((ref) => IntroSeen(_NoStore(), seen: true));
