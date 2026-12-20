import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/journal_export_service.dart';
import '../services/mem0_memory_service.dart' show mem0RecallEnabled;
import '../services/markdown_export.dart';
import '../services/sealed_export.dart';
import '../services/sealed_paging.dart';
import 'key_manager_provider.dart' show graphSealerProvider;
import 'pseudonym_provider.dart' show pseudonymServiceProvider;
import 'supabase_provider.dart';

/// How a built vault reaches the user: zipped and handed to the iOS share
/// sheet. Tests override it so the real sheet never opens.
final shareVaultProvider = Provider<ShareVault>((ref) => shareVaultZip);

/// The whole user's memory as one vault. No screen uses it yet; LM-16, LM-27
/// or LM-31 will add the entry point.
final allMemoryExportProvider = Provider<AllMemoryExport>((ref) {
  final supabase = ref.watch(supabaseServiceProvider);
  final commits = ref.watch(notebookCommitServiceProvider);
  return AllMemoryExport(
    listNotebooks: supabase.listNotebooks,
    loadNotebookState: (id) async =>
        (await commits.getNotebookSnapshot(id))?.state,
  );
});

/// "Export my journal" (LM-52): the RPC plus the zip's contents.
final journalExportServiceProvider = Provider<JournalExportService>((ref) {
  final client = ref.watch(supabaseClientProvider);
  final supabase = ref.watch(supabaseServiceProvider);
  return JournalExportService(
    rpc: (fn, params) => client.rpc(fn, params: params),
    listNotebookIds: () async => [
      for (final n in await supabase.listNotebooks()) n.id,
    ],
    // LM-97: sealed words are opened on the phone, never by the server.
    unseal: SealedExportUnsealer(
      codec: ref.watch(graphSealerProvider),
      read: (table, columns, notebookIds) => readSealedRows(
          client, table, columns, sealedTableKeys[table]!,
          notebookIds: notebookIds),
    ).unseal,
    // MP-04: Mem0's notes go into the file too (behind MEM0_RECALL_ENABLED).
    mem0Export: mem0RecallEnabled
        ? () => ref.read(mem0MemoryServiceProvider).exportAll(
            rehydrate: ref.read(pseudonymServiceProvider).rehydrateModelOutput)
        : null,
  );
});
