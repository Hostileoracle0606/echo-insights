import 'package:lumen/services/sealed_forget_service.dart';

class _NoCodec implements RowCodec {
  @override
  Future<Map<String, dynamic>> openRow({
    required String notebookId,
    required String table,
    required String rowId,
    required String fieldSet,
    required List<int> envelope,
  }) =>
      throw StateError('no sealed rows in this test');

  @override
  Future<({String keyId, List<int> envelope})> sealRow({
    required String notebookId,
    required String table,
    required String rowId,
    required String fieldSet,
    required Map<String, dynamic> payload,
  }) =>
      throw StateError('no sealed rows in this test');
}

/// A Forget service for an account with no sealed rows (tests that run a
/// forget without a database).
SealedForgetService noSealedRows() => SealedForgetService(
      readRows: (table, columns) async => const [],
      rewrite: (rows) async => {'rewritten': rows.length},
      codec: _NoCodec(),
    );
