import 'dart:isolate';

import '../models/journal_export.dart';
import 'markdown_export.dart';

/// "Export my journal" (LM-52): fetches the whole journal through the
/// `export_my_data` RPC and builds the zip's contents.
///
/// One RPC answering for a long-time user's every notebook could run past the
/// database's statement timeout, so the app asks for [chunkSize] notebooks at
/// a time (the RPC's optional `p_notebook_ids` narrows the caller's own
/// notebooks) and stitches the answers together.
class JournalExportService {
  final Future<dynamic> Function(String function, Map<String, dynamic> params)
  _rpc;

  /// The caller's notebook ids, newest first.
  final Future<List<String>> Function() _listNotebookIds;

  /// Puts the words of sealed rows back (LM-97): the phone opens them. Null
  /// for an account with nothing sealed (tests).
  final Future<Map<String, dynamic>> Function(Map<String, dynamic> chunk)?
      _unseal;

  /// MP-04: the user's Mem0 memories (GET /v1/memory/export, names
  /// restored). They fill `export_my_data`'s `mem0` line, which says they are
  /// exported through the Lambda route. Null when Mem0 is off.
  final Future<List<Map<String, dynamic>>> Function()? _mem0Export;

  const JournalExportService({
    required Future<dynamic> Function(String, Map<String, dynamic>) rpc,
    required Future<List<String>> Function() listNotebookIds,
    this.chunkSize = 10,
    Future<Map<String, dynamic>> Function(Map<String, dynamic> chunk)? unseal,
    Future<List<Map<String, dynamic>>> Function()? mem0Export,
  }) : _rpc = rpc,
       _listNotebookIds = listNotebookIds,
       _unseal = unseal,
       _mem0Export = mem0Export;

  final int chunkSize;

  /// Fetches every notebook, oldest first. [onProgress] reports notebooks
  /// fetched so far. Errors are rethrown as they are; callers show a fixed
  /// message and must not print them (a parse error can quote content).
  Future<JournalExport> fetch({
    void Function(int done, int total)? onProgress,
  }) async {
    final ids = (await _listNotebookIds()).reversed.toList();
    onProgress?.call(0, ids.length);

    JournalExport? first;
    final notebooks = <ExportedNotebook>[];
    for (var i = 0; i < ids.length; i += chunkSize) {
      final chunk = ids.sublist(
        i,
        i + chunkSize > ids.length ? ids.length : i + chunkSize,
      );
      final data = await _rpc('export_my_data', {'p_notebook_ids': chunk});
      final unseal = _unseal;
      final part = JournalExport.fromJson(
        unseal == null
            ? data as Map<String, dynamic>
            : await unseal(data as Map<String, dynamic>),
      );
      first ??= part;
      notebooks.addAll(part.notebooks);
      onProgress?.call(notebooks.length.clamp(0, ids.length), ids.length);
    }

    // No notebooks: ask once with no filter, so the file still carries the
    // server's version and timestamp.
    first ??= JournalExport.fromJson(
      await _rpc('export_my_data', const {}) as Map<String, dynamic>,
    );
    final extra = {...first.extra};
    final mem0Export = _mem0Export;
    if (mem0Export != null) {
      try {
        extra['mem0'] = {'included': true, 'memories': await mem0Export()};
      } catch (_) {
        // Never silently left out (MP-04).
        extra['mem0'] = {
          'included': false,
          'note': 'Mem0 memories could not be fetched for this export. '
              'Export again to include them.',
        };
      }
    }
    return JournalExport(
      version: first.version,
      exportedAt: first.exportedAt,
      notebooks: notebooks,
      extra: extra,
    );
  }

  /// Builds the zip's contents off the UI isolate.
  Future<MarkdownVault> build(JournalExport export) =>
      Isolate.run(() => buildJournalExportBundle(export));
}
