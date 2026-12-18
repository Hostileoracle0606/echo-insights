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

  /// Asks again after setup or a restore.
  Future<KeyStatus> refresh() async {
    state = const AsyncLoading();
    state = await AsyncValue.guard(
        () => ref.read(keySetupServiceProvider).status());
    return state.requireValue;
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
