import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../env.dart';
import '../services/account_auth_service.dart';
import '../services/account_deletion_service.dart';
import '../services/deletion_pending_store.dart';
import '../services/card_brief_sealing.dart' show byteaFromJson;
import '../services/conversation_state_service.dart';
import '../services/pseudonym_store.dart';
import '../services/unfinished_forgets.dart';
import '../services/sealed_forget_service.dart';
import '../services/sealed_paging.dart';
import '../services/extract_graph_service.dart';
import '../services/fresh_access_token.dart';
import '../services/memory_control_service.dart';
import '../services/memory_correction_service.dart';
import '../services/mem0_memory_service.dart';
import '../services/mem0_rebuild_service.dart';
import '../services/memory_fact_service.dart';
import '../services/model_inputs.dart';
import '../services/notebook_commit_service.dart';
import '../services/notebook_runtime_service.dart';
import '../services/session_brief_service.dart';
import '../logic/card_drafter.dart';
import '../services/session_card_service.dart';
import '../services/session_deletion_service.dart';
import '../services/supabase_service.dart';
import '../services/transcript_retention_service.dart';
import '../services/transcript_store.dart';
import 'forget_redactor_provider.dart';
import 'auth_provider.dart';
import 'key_manager_provider.dart';
import 'pseudonym_provider.dart';
import 'shared_log_provider.dart';
import 'voice_services_provider.dart' show deletedAccountCleanupProvider;

final supabaseClientProvider = Provider<SupabaseClient>((ref) {
  return Supabase.instance.client;
});

TokenSnapshot? _snapshot(Session? session) => session == null
    ? null
    : (accessToken: session.accessToken, expiresAt: session.expiresAt);

/// The runtime and extraction calls authenticate with this: a token that
/// has expired (e.g. at launch, before Supabase's background refresh lands)
/// is refreshed first instead of being sent and rejected with 401.
Future<String?> _accessToken(SupabaseClient client) => freshAccessToken(
      current: () => _snapshot(client.auth.currentSession),
      refresh: () async =>
          _snapshot((await client.auth.refreshSession()).session),
    );

final supabaseServiceProvider = Provider<SupabaseService>((ref) {
  return SupabaseService(ref.watch(supabaseClientProvider));
});

/// Sign in with Apple, passkeys and the device list (LM-58).
final accountAuthServiceProvider = Provider<AccountAuthService>((ref) {
  return AccountAuthService(
    SupabaseAuthGateway(ref.watch(supabaseClientProvider)),
  );
});

/// The "deletion pending" marker (a deletion not yet confirmed as queued).
final deletionPendingStoreProvider = Provider<DeletionPendingStore>((ref) {
  return KeychainDeletionPendingStore();
});

/// "Delete my account" (LM-116): the `delete-account` edge function.
final accountDeletionServiceProvider = Provider<AccountDeletionService>((ref) {
  return AccountDeletionService(
    auth: ref.watch(accountAuthServiceProvider),
    gateway: SupabaseDeleteAccountGateway(ref.watch(supabaseClientProvider)),
    store: ref.watch(deletionPendingStoreProvider),
    cleanup: ref.watch(deletedAccountCleanupProvider),
  );
});

final notebookCommitServiceProvider = Provider<NotebookCommitService>((ref) {
  return NotebookCommitService(
    ref.watch(supabaseClientProvider),
    sealer: ref.watch(graphSealerProvider),
  );
});

final conversationStateServiceProvider =
    Provider<ConversationStateService>((ref) {
  return ConversationStateService(
    ref.watch(supabaseClientProvider),
    sealer: ref.watch(graphSealerProvider),
  );
});

final memoryCorrectionServiceProvider =
    Provider<MemoryCorrectionService>((ref) {
  return MemoryCorrectionService(ref.watch(supabaseClientProvider));
});

final memoryFactServiceProvider = Provider<MemoryFactService>((ref) {
  return MemoryFactService(ref.watch(supabaseClientProvider));
});

final memoryControlServiceProvider = Provider<MemoryControlService>((ref) {
  return MemoryControlService(ref.watch(supabaseClientProvider));
});

final sessionDeletionServiceProvider = Provider<SessionDeletionService>((ref) {
  return SessionDeletionService(ref.watch(supabaseClientProvider));
});

final transcriptRetentionServiceProvider =
    Provider<TranscriptRetentionService>((ref) {
  return TranscriptRetentionService(ref.watch(supabaseClientProvider));
});

final notebookRuntimeServiceProvider = Provider<NotebookRuntimeService>((ref) {
  final client = ref.watch(supabaseClientProvider);
  return NotebookRuntimeService(
    baseUrl: Env.notebookRuntimeUrl,
    accessTokenProvider: () => _accessToken(client),
  );
});

/// Mem0 recall for the live memory tool (MEM0_RECALL_ENABLED). The live
/// tool's budget (3.5 s, name swap included) is enforced by recallMemory; the
/// service's own timeout is only a backstop.
final mem0MemoryServiceProvider = Provider<Mem0MemoryService>((ref) {
  final client = ref.watch(supabaseClientProvider);
  return Mem0MemoryService(
    baseUrl: Env.notebookRuntimeUrl,
    accessTokenProvider: () => _accessToken(client),
    timeout: const Duration(seconds: 5),
  );
});

/// MEM0_RECALL_ENABLED, as a provider so tests can turn it on.
final mem0RecallEnabledProvider = Provider<bool>((ref) => mem0RecallEnabled);

/// The signed-in user's id, or null.
final mem0SignedInUserIdProvider = Provider<String?>(
    (ref) => ref.watch(authProvider).valueOrNull?.id);

/// Calls mem0_recall_status() as the signed-in user.
final mem0RecallStatusFetchProvider = Provider<Future<Object?> Function()>((ref) {
  final client = ref.watch(supabaseClientProvider);
  return () async => client.rpc('mem0_recall_status');
});

/// True when Mem0 recall is paused for the signed-in user (an erasure at its
/// attempt cap; see mem0_recall_status). False with the flag off, signed out,
/// or on any failure. Rebuilt when the user changes, so another account's
/// state is never shown; auto-disposed, and invalidated when the app resumes
/// (Mem0PausedNotice), so the notice clears once the erasure is resolved.
final mem0RecallPausedProvider = FutureProvider.autoDispose<bool>((ref) async {
  if (!ref.watch(mem0RecallEnabledProvider)) return false;
  final userId = ref.watch(mem0SignedInUserIdProvider);
  if (userId == null) return false;
  final fetch = ref.watch(mem0RecallStatusFetchProvider);
  try {
    return mem0RecallPausedFrom(await fetch());
  } catch (_) {
    return false;
  }
});

/// Skips Mem0 for 60 s after two timeouts in a row (one per app run).
final mem0BreakerProvider = Provider<Mem0CircuitBreaker>((ref) => Mem0CircuitBreaker());

/// Rebuilds and first-time backfills Mem0 from this phone's journal
/// (MEM0_RECALL_ENABLED). Pseudonymization happens here, never on the server.
final mem0RebuildRunnerProvider = Provider<Mem0RebuildRunner>((ref) {
  final client = ref.watch(supabaseClientProvider);
  final forgotten = ref.watch(forgetRedactorProvider);
  final pseudonyms = ref.watch(pseudonymServiceProvider);
  final runner = Mem0RebuildRunner(Mem0RebuildService(
    gateway: SupabaseMem0RebuildGateway(client,
        sealer: ref.watch(graphSealerProvider)),
    store: FileMem0RebuildStore(),
    baseUrl: Env.notebookRuntimeUrl,
    accessTokenProvider: () => _accessToken(client),
    userId: () => client.auth.currentUser?.id,
    dehydrateAll: pseudonyms.dehydrateAll,
    redact: forgotten.redact,
    ensureRedactorLoaded: forgotten.ensureLoaded,
  ));
  ref.onDispose(runner.stop);
  return runner;
});

/// Forget on ciphertext (MVP): opens, redacts, reseals and uploads the sealed
/// rows that name a forgotten person. Reads only rows the caller owns (RLS).
final sealedForgetProvider = Provider<SealedForgetService>((ref) {
  final client = ref.watch(supabaseClientProvider);
  final cards = ref.watch(cardBriefSealerProvider);
  return SealedForgetService(
    readRows: (table, columns) =>
        readSealedRows(client, table, columns, sealedTableKeys[table]!),
    rewrite: (rows) =>
        client.rpc('rewrite_sealed_rows', params: {'p_rows': rows}),
    codec: ref.watch(graphSealerProvider),
    checkBrief: (forgotten) async {
      final row = await client
          .from('session_briefs')
          .select('enc_v, payload, audio')
          .eq('enc_v', 1)
          .maybeSingle();
      if (row == null) return null;
      final opened = await cards.openBrief(Map<String, dynamic>.from(row));
      final payload = byteaFromJson(row['payload']);
      if (opened == null || payload == null) return null;
      return (
        names: forgotten.jsonNames(opened.brief),
        hash: SealedForgetService.hashOf(payload),
      );
    },
  );
});

final extractGraphServiceProvider = Provider<ExtractGraphService>((ref) {
  final client = ref.watch(supabaseClientProvider);
  return ExtractGraphService(
    baseUrl: Env.notebookRuntimeUrl,
    accessTokenProvider: () => _accessToken(client),
    pseudonyms: ref.watch(pseudonymServiceProvider),
    log: ref.watch(sharedLogProvider),
    forgotten: ref.watch(forgetRedactorProvider),
    factKeys: (ids) => ref.read(memoryFactServiceProvider).listFactKeys(ids),
  );
});

/// What the closing card and the brief are written from, read as the user
/// so the names can be swapped on the device first (LM-56).
final modelInputSourceProvider = Provider<ModelInputSource>((ref) {
  return SupabaseModelInputs(
    ref.watch(supabaseClientProvider),
    graph: ref.watch(graphSealerProvider),
    turns: ref.watch(graphSealerProvider),
  );
});

/// The closing card for a conversation (LM-15): written by the notebook
/// runtime, read back from `session_cards` (owner-only RLS).
final sessionCardServiceProvider = Provider<SessionCardService>((ref) {
  final client = ref.watch(supabaseClientProvider);
  return SessionCardService(
    baseUrl: Env.notebookRuntimeUrl,
    accessTokenProvider: () => _accessToken(client),
    inputs: ref.watch(modelInputSourceProvider),
    pseudonyms: ref.watch(pseudonymServiceProvider),
    log: ref.watch(sharedLogProvider),
    rpc: (fn, [params]) => client.rpc(fn, params: params),
    sealer: ref.watch(cardBriefSealerProvider),
    forgotten: ref.watch(forgetRedactorProvider),
    readCard: (notebookId) async {
      final row = await client
          .from('session_cards')
          .select('card, enc_v, payload')
          .eq('notebook_id', notebookId)
          .maybeSingle();
      return row == null ? null : Map<String, dynamic>.from(row);
    },
  );
});

/// Drafts the closing card in the background while a conversation goes on,
/// so leaving shows it at once (see CardDrafter).
final cardDrafterProvider = Provider<CardDrafter>((ref) {
  // Read lazily: building the drafter must never touch the runtime, since
  // it is called from the turn-commit path; a failing draft is caught there.
  return CardDrafter(
    draft: (notebookId) =>
        ref.read(sessionCardServiceProvider).draft(notebookId),
  );
});

final transcriptStoreProvider = Provider<TranscriptStore>((ref) {
  return SupabaseTranscriptStore(
    ref.watch(supabaseClientProvider),
    sealer: ref.watch(graphSealerProvider),
  );
});

/// The session brief (LM-40): written by the notebook runtime, read and
/// marked played through owner-scoped RPCs.
final sessionBriefServiceProvider = Provider<SessionBriefService>((ref) {
  final client = ref.watch(supabaseClientProvider);
  return SessionBriefService(
    baseUrl: Env.notebookRuntimeUrl,
    accessTokenProvider: () => _accessToken(client),
    rpc: (fn, [params]) => client.rpc(fn, params: params),
    inputs: ref.watch(modelInputSourceProvider),
    pseudonyms: ref.watch(pseudonymServiceProvider),
    log: ref.watch(sharedLogProvider),
    sealer: ref.watch(cardBriefSealerProvider),
    forgotten: ref.watch(forgetRedactorProvider),
    registerUserDataKey:
        ref.watch(notebookKeyDirectoryProvider).registerUserDataKey,
    readBriefRow: () async {
      final row = await client
          .from('session_briefs')
          .select(
              'source_notebook_id, source_revision, created_at, played_at, sample_rate, audio, enc_v, payload')
          .maybeSingle();
      return row == null ? null : Map<String, dynamic>.from(row);
    },
  );
});

/// Forgets that started and are not known to have finished (Keychain), per
/// account. See `UnfinishedForgetStore`.
final unfinishedForgetsProvider = Provider<UnfinishedForgetStore>((ref) {
  return UnfinishedForgetStore(
    KeychainPseudonymStore(null, KeychainPseudonymStore.unfinishedForgetsKey),
    userId: () => ref.read(authProvider).valueOrNull?.id,
  );
});
