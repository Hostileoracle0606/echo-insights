import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// Which accounts on this phone have a key whose twelve words have not been
/// written down yet. An account that is not listed is never reminded: it was
/// set up before the words could wait, or it came back with them.
abstract interface class WordsPendingStore {
  Future<bool> read(String userId);
  Future<void> write(String userId);
  Future<void> clear(String userId);
  Future<void> clearAll();
}

/// The account ids, one a line, in the app's support directory. The words
/// themselves are never here; the key manager holds them.
class FileWordsPendingStore implements WordsPendingStore {
  FileWordsPendingStore({Future<Directory> Function()? directoryProvider})
      : _directoryProvider =
            directoryProvider ?? getApplicationSupportDirectory;

  final Future<Directory> Function() _directoryProvider;

  Future<File> _file() async =>
      File('${(await _directoryProvider()).path}/words_pending');

  Future<Set<String>> _all() async {
    final file = await _file();
    return await file.exists()
        ? (await file.readAsLines()).where((id) => id.isNotEmpty).toSet()
        : {};
  }

  Future<void> _save(Set<String> ids) async {
    final file = await _file();
    await file.parent.create(recursive: true);
    await file.writeAsString(ids.join('\n'), flush: true);
  }

  @override
  Future<bool> read(String userId) async => (await _all()).contains(userId);

  @override
  Future<void> write(String userId) async => _save((await _all())..add(userId));

  @override
  Future<void> clear(String userId) async =>
      _save((await _all())..remove(userId));

  @override
  Future<void> clearAll() async {
    final file = await _file();
    if (await file.exists()) await file.delete();
  }
}
