import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/words_pending_store.dart';
import 'auth_provider.dart';

final wordsPendingStoreProvider =
    Provider<WordsPendingStore>((_) => FileWordsPendingStore());

/// Whether this account still has to write its twelve words down. Its key is
/// made silently before the first conversation, so the words come later.
class WordsPending extends AsyncNotifier<bool> {
  @override
  Future<bool> build() async {
    final user = ref.watch(authProvider.select((u) => u.valueOrNull?.id));
    if (user == null) return false;
    return ref.read(wordsPendingStoreProvider).read(user);
  }

  /// Before a key is made for [userId]. Throws when it cannot be recorded: a
  /// key nobody is ever asked to write down must not be made.
  Future<void> owed(String userId) async {
    await ref.read(wordsPendingStoreProvider).write(userId);
    ref.invalidateSelf();
  }

  /// The words were written down and checked.
  Future<void> written(String userId) async {
    await ref.read(wordsPendingStoreProvider).clear(userId);
    ref.invalidateSelf();
  }
}

final wordsPendingProvider =
    AsyncNotifierProvider<WordsPending, bool>(WordsPending.new);
