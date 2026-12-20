import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/key_setup_service.dart';
import 'auth_provider.dart';
import 'key_manager_provider.dart';
import 'supabase_provider.dart';

/// First-run key setup and the status check (MVP). The user id comes from
/// the auth stream, the same account every other service reads.
final keySetupServiceProvider = Provider<KeySetupService>((ref) {
  final client = ref.watch(supabaseClientProvider);
  return KeySetupService(
    keys: ref.watch(keyManagerProvider),
    rpc: (fn, [params]) => client.rpc(fn, params: params),
    readBundle: () async {
      final row = await client
          .from('key_bundles')
          .select('wrapped_master, kdf, mk_version, check_ct, encrypted_at')
          .maybeSingle();
      return row == null ? null : Map<String, dynamic>.from(row);
    },
    userId: () => ref.read(authProvider).valueOrNull?.id,
  );
});

/// Where this account stands: ready, needs setup, or needs the phrase. Signed
/// out means nothing to gate. Rebuilt per account.
class KeyStatusNotifier extends AsyncNotifier<KeyStatus> {
  @override
  Future<KeyStatus> build() async {
    final user = ref.watch(authProvider).valueOrNull;
    if (user == null) return KeyStatus.ready;
    return ref.read(keySetupServiceProvider).status();
  }

  /// Asks again after setup or a restore. A failed check is returned as null
  /// (never thrown) and is not kept: the next ask runs the check again.
  Future<KeyStatus?> refresh() async {
    state = const AsyncLoading();
    final next = await AsyncValue.guard(
        () => ref.read(keySetupServiceProvider).status());
    if (next.hasError) {
      ref.invalidate(keyStatusProvider);
      return null;
    }
    state = next;
    return next.requireValue;
  }
}

final keyStatusProvider =
    AsyncNotifierProvider<KeyStatusNotifier, KeyStatus>(KeyStatusNotifier.new);

/// Whether "your conversations are encrypted" may be said for this account
/// (item 3 and 8): keys here, flagged, and no old plaintext rows. False while
/// unknown.
final conversationsEncryptedProvider = FutureProvider<bool>((ref) async {
  final user = ref.watch(authProvider).valueOrNull;
  if (user == null) return false;
  // Re-asked after setup or a restore.
  ref.watch(keyStatusProvider);
  return ref.read(keySetupServiceProvider).conversationsEncrypted();
});

/// The three-way answer about old plaintext rows (see [OldRows]), for the
/// wording about what Supabase holds.
final oldRowsProvider = FutureProvider<OldRows>((ref) async {
  final user = ref.watch(authProvider).valueOrNull;
  if (user == null) return OldRows.unknown;
  ref.watch(keyStatusProvider);
  return ref.read(keySetupServiceProvider).oldRows();
});

/// Locks the key manager and forgets the notebook keys when the signed-in user
/// changes or signs out (review A4), so one account's keys never serve another.
/// Watched once from the app root.
final keyLifecycleProvider = Provider<void>((ref) {
  final keys = ref.watch(keyManagerProvider);
  final directory = ref.watch(notebookKeyDirectoryProvider);
  final sealer = ref.watch(graphSealerProvider);
  ref.listen(authProvider, (previous, next) {
    final before = previous?.valueOrNull?.id;
    final after = next.valueOrNull?.id;
    if (before != null && before != after) {
      keys.lock();
      directory.clear();
      // Sealed changes waiting for an answer belong to the account that
      // sealed them.
      unawaited(sealer.clearPending());
    }
  });
});

/// Whether this account's conversations are sealed on the phone (keys here and
/// the account flagged encrypted). Unlike [conversationsEncryptedProvider] it
/// does not wait for old plaintext rows to be gone: Forget behaves as for a
/// sealed account from the first sealed row on.
final sealedAccountProvider = Provider<bool>((ref) =>
    ref.watch(authProvider).valueOrNull != null &&
    ref.watch(keyStatusProvider).valueOrNull == KeyStatus.ready);
