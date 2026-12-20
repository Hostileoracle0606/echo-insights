import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../crypto/lumen_crypto.dart';
import '../services/card_brief_sealing.dart';
import '../services/graph_sealing.dart';
import '../services/notebook_key_directory.dart';
import 'auth_provider.dart';
import 'supabase_provider.dart' show supabaseClientProvider;

/// The device's key manager (LM-90): the Secure Enclave vault and Argon2id.
/// One per app, so every service seals and opens with the same loaded keys.
final keyManagerProvider = Provider<KeyManager>(
  (ref) => DefaultKeyManager(vault: SecureEnclaveDeviceKeyVault()),
);

/// Finds or makes the key that seals a notebook, and registers the user-data
/// key the brief is sealed under (LM-93).
final notebookKeyDirectoryProvider = Provider<NotebookKeyDirectory>((ref) {
  final client = ref.watch(_clientProvider);
  return NotebookKeyDirectory(
    keys: ref.watch(keyManagerProvider),
    readKeys: (notebookId) async {
      final rows = await client
          .from('wrapped_keys')
          .select(
              'key_id, purpose, notebook_id, wrapped, mk_version, retired_at')
          .eq('notebook_id', notebookId);
      return [for (final row in rows) Map<String, dynamic>.from(row)];
    },
    rpc: (fn, [params]) => client.rpc(fn, params: params),
  );
});

/// Seals and opens the closing card and the brief. The ciphertext waits in
/// the app's support directory until its save is answered.
final cardBriefSealerProvider = Provider<CardBriefSealer>((ref) {
  final client = ref.watch(_clientProvider);
  return CardBriefSealer(
    keys: ref.watch(keyManagerProvider),
    notebookKey: ref.watch(notebookKeyDirectoryProvider).notebookKey,
    userId: () =>
        ref.read(authProvider).valueOrNull?.id ?? client.auth.currentUser?.id,
    pending: FilePendingSealedStore(),
  );
});

/// Seals a merged turn and opens a notebook's rows (LM-94). The sealed change
/// waits in the app's support directory until its save is answered.
final graphSealerProvider = Provider<GraphSealer>((ref) {
  final client = ref.watch(_clientProvider);
  return GraphSealer(
    keys: ref.watch(keyManagerProvider),
    notebookKey: ref.watch(notebookKeyDirectoryProvider).notebookKey,
    userId: () =>
        ref.read(authProvider).valueOrNull?.id ?? client.auth.currentUser?.id,
    rows: (table, notebookId) async {
      final rows = await client.from(table).select().eq('notebook_id', notebookId);
      return [for (final row in rows) Map<String, dynamic>.from(row)];
    },
    revision: (notebookId) async {
      final row = await client
          .from('notebooks')
          .select('revision')
          .eq('id', notebookId)
          .maybeSingle();
      return row == null ? null : (row['revision'] as num).toInt();
    },
    pending: FilePendingChangeStore(),
  );
});

// The app's client (overridable in tests).
final _clientProvider = Provider<SupabaseClient>((ref) {
  return ref.watch(supabaseClientProvider);
});

/// Whether the commit sent under a request id for a notebook still waits for
/// its answer (its sealed bytes are kept and a retry replays them). A Forget
/// does not hold such a commit back, and waits for it to be answered.
final sealedHasPendingProvider =
    Provider<Future<bool> Function(String notebookId, String requestId)>((ref) {
  final GraphSealer sealer;
  try {
    sealer = ref.watch(graphSealerProvider);
  } catch (_) {
    // No sealer exists here at all (no backend in a test): nothing can be
    // waiting. This is different from a sealer whose read FAILS: that throws
    // from hasPending, and the callers treat it as "cannot tell".
    return (notebookId, requestId) async => false;
  }
  return sealer.hasPending;
});

/// Drops the sealed bytes of a commit still waiting for its answer (a Forget
/// does this for other notebooks' turns that name the person).
final sealedReleasePendingProvider =
    Provider<Future<void> Function(String notebookId, String requestId)>(
        (ref) => ref.watch(graphSealerProvider).release);
