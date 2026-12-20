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

/// What a forget would change in sealed rows, counted on the phone for the
/// preview (the server cannot see inside them).
class SealedForgetCounts {
  const SealedForgetCounts({
    this.passages = 0,
    this.cards = 0,
    this.followUps = 0,
    this.askedQuestions = 0,
    this.brief = false,
  });

  /// Saved turns and journal entries that would be rewritten.
  final int passages;
  final int cards;
  final int followUps;
  final int askedQuestions;

  /// A sealed brief that names the person (it would be deleted).
  final bool brief;
}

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
    // The id joins the list only when it is itself a multi-word slug: "will"
    // (the id of "Will Smith") would otherwise make every "will" erasable.
    // ids starting "e-" are skipped by ForgetRedactor.add.
    final multiWordId = slugify(id).split('-').where((w) => w.isNotEmpty).length >= 2;
    return ForgetRedactor()..add(multiWordId ? id : 'e-none', multi);
  }

  final SealedRowReader _read;
  final RewriteCall _rewrite;
  final RowCodec _codec;
  final BriefCheck? _checkBrief;

  static String hashOf(List<int> bytes) => sha256.convert(bytes).toString();

  /// Opens every sealed row and returns what [forgotten] would change.
  ///
  /// [entityIds] are the ids the person goes by: a follow-up or question that
  /// targets one is about them and is deleted, and the id is taken out of an
  /// entry's links.
  Future<List<PendingRewrite>> plan(ForgottenText forgotten,
      {Set<String> entityIds = const {}}) async {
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
      bool Function(Map<String, dynamic> payload)? deleteIf,
      Map<String, dynamic> Function(Map<String, dynamic> payload)? extraWire,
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
        if (deleteIf != null && deleteIf(opened)) {
          out.add(PendingRewrite('${kind}_delete', {
            'kind': '${kind}_delete',
            'notebookId': notebookId,
            'id': id,
            'expect': hashOf(envelope),
          }));
          continue;
        }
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
          if (extraWire != null) ...extraWire(changed),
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
    bool targetsHer(Map<String, dynamic> p) =>
        ((p['targetEntityIds'] as List?)?.cast<String>() ?? const <String>[])
            .any(entityIds.contains);

    bool aboutHer(String relationId) => entityIds.any(
        (id) => relationId.startsWith('${id}__') || relationId.endsWith('__$id'));
    Map<String, dynamic>? entryChange(Map<String, dynamic> p) {
      final next = redactFields(p, const ['text']);
      final e = (p['entityIds'] as List?)?.cast<String>() ?? const <String>[];
      final r = (p['relationIds'] as List?)?.cast<String>() ?? const <String>[];
      final keepE = [for (final id in e) if (!entityIds.contains(id)) id];
      final keepR = [for (final id in r) if (!aboutHer(id)) id];
      if (next == null && keepE.length == e.length && keepR.length == r.length) {
        return null;
      }
      return {...(next ?? p), 'entityIds': keepE, 'relationIds': keepR};
    }

    await each(
      table: 'journal_entries',
      columns: 'id, notebook_id, payload',
      kind: 'entry',
      fieldSet: 'entry',
      rowId: (r) => r['id'] as String,
      redact: entryChange,
      // The readable columns are replaced with the payload's links.
      extraWire: (p) => {
        'entityIds': p['entityIds'],
        'relationIds': p['relationIds'],
      },
    );
    await each(
      table: 'follow_ups',
      columns: 'id, notebook_id, payload',
      kind: 'follow_up',
      fieldSet: 'follow_up',
      rowId: (r) => r['id'] as String,
      redact: (p) => redactFields(p, const ['question', 'reason']),
      deleteIf: (p) => targetsHer(p),
    );
    await each(
      table: 'asked_questions',
      columns: 'id, notebook_id, payload',
      kind: 'asked_question',
      fieldSet: 'asked_question',
      rowId: (r) => r['id'] as String,
      redact: (p) => redactFields(p, const ['question']),
      deleteIf: (p) => targetsHer(p),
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

  /// What [plan] would change, as counts. Nothing is changed.
  Future<SealedForgetCounts> counts(ForgottenText forgotten,
      {Set<String> entityIds = const {}}) async {
    final plan = await this.plan(forgotten, entityIds: entityIds);
    int of(Set<String> kinds) => plan.where((p) => kinds.contains(p.kind)).length;
    return SealedForgetCounts(
      passages: plan.where((p) => p.isPassage).length,
      cards: of({'card'}),
      followUps: of({'follow_up', 'follow_up_delete'}),
      askedQuestions: of({'asked_question', 'asked_question_delete'}),
      brief: of({'brief_delete'}) > 0,
    );
  }

  /// How many saved turns and entries naming the person would be rewritten.
  Future<int> countPassages(ForgottenText forgotten,
          {Set<String> entityIds = const {}}) async =>
      (await counts(forgotten, entityIds: entityIds)).passages;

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

  Future<int> run(ForgottenText forgotten,
          {Set<String> entityIds = const {}}) async =>
      apply(await plan(forgotten, entityIds: entityIds));
}
