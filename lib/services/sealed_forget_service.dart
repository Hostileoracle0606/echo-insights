import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../logic/forget_redaction.dart' show ForgetRedactor;
import '../logic/forgotten_text.dart';
import '../logic/slugify.dart';
import 'card_brief_sealing.dart' show byteaFromJson;

/// Seals and opens one sealed row for the forget (MVP, LM-96/99 minimum).
/// Implemented by `GraphSealer`: same keys, same contexts as the row's writer.
abstract interface class RowCodec {
  Future<Map<String, dynamic>> openRow({
    required String notebookId,
    required String table,
    required String rowId,
    required String fieldSet,
    required List<int> envelope,
  });

  Future<({String keyId, List<int> envelope})> sealRow({
    required String notebookId,
    required String table,
    required String rowId,
    required String fieldSet,
    required Map<String, dynamic> payload,
  });
}

/// Every sealed (`enc_v` 1) row of [table] the signed-in user owns, with
/// [columns] (comma-separated). Pages inside.
typedef SealedRowReader = Future<List<Map<String, dynamic>>> Function(
    String table, String columns);

/// `rewrite_sealed_rows`: one call, all or nothing.
typedef RewriteCall = Future<Object?> Function(List<Map<String, dynamic>> rows);

/// Opens the user's sealed brief and says whether it names someone forgotten;
/// null when there is no sealed brief.
typedef BriefCheck = Future<({bool names, String hash})?> Function(
    ForgottenText forgotten);

/// One row that would change.
class PendingRewrite {
  PendingRewrite(this.kind, this.wire);

  /// `turn`, `entry`, `follow_up`, `asked_question`, `state`, `card` or
  /// `brief_delete`.
  final String kind;
  final Map<String, dynamic> wire;

  /// Counts as a "passage" in the Forget preview (a turn or an entry).
  bool get isPassage => kind == 'turn' || kind == 'entry';
}

/// Forget on ciphertext. The server cannot read a sealed row, so the phone
/// opens every sealed row that may name the person, redacts it with the same
/// rules as everywhere else ("someone"), seals it again and sends the lot in
/// one `rewrite_sealed_rows` call: all or nothing, and a row that changed
/// since it was read fails the call rather than being overwritten.
///
/// One call carries at most [maxRowsPerCall] rows (the server's cap, equal to
/// the old preview cap of 500 passages); beyond that, chunks, each atomic.
class SealedForgetService {
  SealedForgetService({
    required SealedRowReader readRows,
    required RewriteCall rewrite,
    required RowCodec codec,
    BriefCheck? checkBrief,
  })  : _read = readRows,
        _rewrite = rewrite,
        _codec = codec,
        _checkBrief = checkBrief;

  static const maxRowsPerCall = 500;

  /// What to redact for forgetting [id] under [names], or null when nothing
  /// may be: only names of two or more words are erased from saved words (R34:
  /// a one-word name such as "Will" would change ordinary words, so a trace
  /// stays, as the Forget screen already says). Built fresh, never the
  /// account's own list: that list holds hashes, so it cannot tell one-word
  /// names from the rest.
  static ForgottenText? redactorFor(String id, Iterable<String> names) {
    final multi = [
      for (final n in names)
        if (slugify(n).split('-').where((w) => w.isNotEmpty).length >= 2) n,
    ];
    if (multi.isEmpty) return null;
    return ForgetRedactor()..add(id, multi);
  }

  final SealedRowReader _read;
  final RewriteCall _rewrite;
  final RowCodec _codec;
  final BriefCheck? _checkBrief;

  static String hashOf(List<int> bytes) => sha256.convert(bytes).toString();

  /// Opens every sealed row and returns what [forgotten] would change.
  Future<List<PendingRewrite>> plan(ForgottenText forgotten) async {
    if (forgotten.isEmpty) return const [];
    final out = <PendingRewrite>[];

    Future<void> each({
      required String table,
      required String columns,
      required String kind,
      required String fieldSet,
      required String Function(Map<String, dynamic> row) rowId,
      required Map<String, dynamic>? Function(Map<String, dynamic> payload)
          redact,
    }) async {
      for (final row in await _read(table, columns)) {
        final envelope = byteaFromJson(row['payload']);
        final notebookId = row['notebook_id'] as String?;
        if (envelope == null || notebookId == null) continue;
        final id = rowId(row);
        final opened = await _codec.openRow(
          notebookId: notebookId,
          table: table,
          rowId: id,
          fieldSet: fieldSet,
          envelope: envelope,
        );
        final changed = redact(opened);
        if (changed == null) continue;
        final sealed = await _codec.sealRow(
          notebookId: notebookId,
          table: table,
          rowId: id,
          fieldSet: fieldSet,
          payload: changed,
        );
        out.add(PendingRewrite(kind, {
          'kind': kind,
          'notebookId': notebookId,
          'id': id,
          'keyId': sealed.keyId,
          'payload': base64Encode(sealed.envelope),
          'expect': hashOf(envelope),
        }));
      }
    }

    /// [payload] with [keys] redacted when any of them names someone.
    Map<String, dynamic>? redactFields(
        Map<String, dynamic> payload, List<String> keys) {
      var changed = false;
      final next = Map<String, dynamic>.of(payload);
      for (final key in keys) {
        final v = payload[key];
        if (v is String && forgotten.names(v)) {
          next[key] = forgotten.redact(v);
          changed = true;
        }
      }
      return changed ? next : null;
    }

    await each(
      table: 'conversation_turns',
      columns: 'notebook_id, turn_id, payload',
      kind: 'turn',
      fieldSet: 'turn',
      rowId: (r) => r['turn_id'] as String,
      redact: (p) => redactFields(p, const ['text', 'contextText']),
    );
    await each(
      table: 'journal_entries',
      columns: 'id, notebook_id, payload',
      kind: 'entry',
      fieldSet: 'entry',
      rowId: (r) => r['id'] as String,
      redact: (p) => redactFields(p, const ['text']),
    );
    await each(
      table: 'follow_ups',
      columns: 'id, notebook_id, payload',
      kind: 'follow_up',
      fieldSet: 'follow_up',
      rowId: (r) => r['id'] as String,
      redact: (p) => redactFields(p, const ['question', 'reason']),
    );
    await each(
      table: 'asked_questions',
      columns: 'id, notebook_id, payload',
      kind: 'asked_question',
      fieldSet: 'asked_question',
      rowId: (r) => r['id'] as String,
      redact: (p) => redactFields(p, const ['question']),
    );
    Map<String, dynamic>? wholeJson(Map<String, dynamic> p) =>
        forgotten.jsonNames(p)
            ? (forgotten.redactJson(p) as Map).cast<String, dynamic>()
            : null;
    await each(
      table: 'conversation_state',
      columns: 'notebook_id, payload',
      kind: 'state',
      fieldSet: 'state',
      rowId: (r) => r['notebook_id'] as String,
      redact: wholeJson,
    );
    await each(
      table: 'session_cards',
      columns: 'notebook_id, payload',
      kind: 'card',
      fieldSet: 'card',
      rowId: (r) => r['notebook_id'] as String,
      redact: wholeJson,
    );
    final brief = await _checkBrief?.call(forgotten);
    if (brief != null && brief.names) {
      out.add(PendingRewrite(
          'brief_delete', {'kind': 'brief_delete', 'expect': brief.hash}));
    }
    return out;
  }

  /// How many saved turns and entries naming the person would be rewritten.
  /// Nothing is changed.
  Future<int> countPassages(ForgottenText forgotten) async =>
      (await plan(forgotten)).where((p) => p.isPassage).length;

  /// Sends [plan]. Throws if the server refuses a chunk (nothing in that chunk
  /// changed). Returns how many rows were rewritten.
  Future<int> apply(List<PendingRewrite> plan) async {
    var done = 0;
    for (var i = 0; i < plan.length; i += maxRowsPerCall) {
      final chunk = plan.skip(i).take(maxRowsPerCall).toList();
      final result = await _rewrite([for (final p in chunk) p.wire]);
      if (result is! Map || result['rewritten'] != chunk.length) {
        throw const FormatException('Invalid rewrite_sealed_rows response');
      }
      done += chunk.length;
    }
    return done;
  }

  Future<int> run(ForgottenText forgotten) async =>
      apply(await plan(forgotten));
}
