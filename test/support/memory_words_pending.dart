import 'package:lumen/services/words_pending_store.dart';

/// Which accounts still owe their twelve words, in memory.
class MemoryWordsPending implements WordsPendingStore {
  final ids = <String>{};

  @override
  Future<bool> read(String userId) async => ids.contains(userId);
  @override
  Future<void> write(String userId) async => ids.add(userId);
  @override
  Future<void> clear(String userId) async => ids.remove(userId);
  @override
  Future<void> clearAll() async => ids.clear();
}
