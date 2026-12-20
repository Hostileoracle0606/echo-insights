import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../logic/fact_records.dart' show isoWithOffset;
import 'mem0_memory_service.dart' show mem0RecallEnabled;
import 'pseudonym_service.dart' show PseudonymSwapFailed;
import 'transcript_store.dart' show TurnSealer, openTurnIfSealed;

/// MP-05/MP-07: Mem0 is written server-side, one turn at a time, but it can
/// only be rebuilt from the device, which alone turns real names into
/// stand-ins. This sends the user's own journal entries (stand-ins and
/// forgotten names already applied), oldest first, in batches, to
/// POST /v1/memory/backfill. It runs in two cases:
///  * the server flagged a rebuild (`mem0_rebuild_requests`: the user forgot
///    someone and the Mem0 store was erased), and
///  * first time with MEM0_RECALL_ENABLED on (this phone has no "backfilled"
///    marker for this account).
/// It is resumable (a cursor is saved after each batch), never throws out of
/// [run], and does nothing with the flag off.

/// Entries per request; the route refuses more.
/// Entries per backfill call. Each add makes several model calls server-side and the route has a
/// ~30 s limit, so small batches finish in one call; leftovers come back as `deferred`.
const mem0BackfillBatchSize = 10;

/// One journal entry: a user turn.
class RebuildEntry {
  const RebuildEntry({
    required this.notebookId,
    required this.entryId,
    required this.text,
    required this.spokenAt,
  });

  final String notebookId;
  final String entryId;
  final String text;
  final DateTime spokenAt;
}

/// Where a run stopped: the last entry sent (or skipped), in read order.
class RebuildCursor {
  const RebuildCursor(this.spokenAt, this.notebookId, this.entryId);

  final DateTime spokenAt;
  final String notebookId;
  final String entryId;

  Map<String, dynamic> toJson() => {
        'spokenAt': spokenAt.toUtc().toIso8601String(),
        'notebookId': notebookId,
        'entryId': entryId,
      };

  static RebuildCursor? fromJson(Object? json) {
    if (json is! Map) return null;
    final at = DateTime.tryParse('${json['spokenAt']}');
    final nb = json['notebookId'];
    final id = json['entryId'];
    if (at == null || nb is! String || id is! String) return null;
    return RebuildCursor(at, nb, id);
  }
}

/// What a run has done so far, kept on the phone for one account.
class RebuildProgress {
  const RebuildProgress({
    required this.owner,
    this.backfilled = false,
    this.startedAt,
    this.cursor,
    this.sent = false,
  });

  final String owner;

  /// Every entry has been sent at least once for this account (the marker).
  final bool backfilled;

  /// When the current run began; sent to complete_mem0_rebuild.
  final DateTime? startedAt;
  final RebuildCursor? cursor;

  /// All entries are sent; only complete_mem0_rebuild is left.
  final bool sent;

  RebuildProgress copyWith({
    bool? backfilled,
    DateTime? startedAt,
    RebuildCursor? cursor,
    bool? sent,
  }) =>
      RebuildProgress(
        owner: owner,
        backfilled: backfilled ?? this.backfilled,
        startedAt: startedAt ?? this.startedAt,
        cursor: cursor ?? this.cursor,
        sent: sent ?? this.sent,
      );

  /// The marker only: a fresh run begins, the old position is dropped.
  RebuildProgress restarted() => RebuildProgress(owner: owner);

  Map<String, dynamic> toJson() => {
        'owner': owner,
        'backfilled': backfilled,
        if (startedAt != null)
          'startedAt': startedAt!.toUtc().toIso8601String(),
        if (cursor != null) 'cursor': cursor!.toJson(),
        'sent': sent,
      };

  static RebuildProgress? fromJson(Object? json) {
    if (json is! Map || json['owner'] is! String) return null;
    return RebuildProgress(
      owner: json['owner'] as String,
      backfilled: json['backfilled'] == true,
      startedAt: DateTime.tryParse('${json['startedAt']}'),
      cursor: RebuildCursor.fromJson(json['cursor']),
      sent: json['sent'] == true,
    );
  }
}

abstract interface class Mem0RebuildStore {
  Future<RebuildProgress?> read();
  Future<void> write(RebuildProgress progress);
  Future<void> clear();
}

/// A small JSON file in the app's support directory. Ids and dates only,
/// never text. Unreadable means empty: the worst case is a repeat backfill,
/// which the server skips entry by entry.
class FileMem0RebuildStore implements Mem0RebuildStore {
  FileMem0RebuildStore({Future<Directory> Function()? directoryProvider})
      : _directoryProvider =
            directoryProvider ?? getApplicationSupportDirectory;

  final Future<Directory> Function() _directoryProvider;

  Future<File> _file() async =>
      File('${(await _directoryProvider()).path}/mem0/rebuild.json');

  @override
  Future<RebuildProgress?> read() async {
    try {
      final file = await _file();
      if (!await file.exists()) return null;
      return RebuildProgress.fromJson(jsonDecode(await file.readAsString()));
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> write(RebuildProgress progress) async {
    final file = await _file();
    await file.parent.create(recursive: true);
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(jsonEncode(progress.toJson()), flush: true);
    await tmp.rename(file.path);
  }

  @override
  Future<void> clear() async {
    try {
      final file = await _file();
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }
}

/// The server flag: a row with a request time and no completion time.
class RebuildRequest {
  const RebuildRequest({required this.requestedAt, this.completedAt});

  final DateTime requestedAt;
  final DateTime? completedAt;

  bool get pending => completedAt == null;
}

/// What the rebuild reads and writes in Supabase.
abstract interface class Mem0RebuildGateway {
  /// The user's latest rebuild request, or null when there is none.
  Future<RebuildRequest?> latestRequest();

  /// complete_mem0_rebuild(p_started_at).
  Future<void> complete(DateTime startedAt);

  /// User entries after [after] (exclusive), oldest first, at most [limit].
  Future<List<RebuildEntry>> entriesAfter(RebuildCursor? after, int limit);
}

class SupabaseMem0RebuildGateway implements Mem0RebuildGateway {
  /// [sealer] opens sealed turns (MVP conversation encryption, PR #62): the
  /// server stores their words as ciphertext (`text` is ''), so they are
  /// opened here, on the phone, with its own key, before the same forget
  /// redaction and name swap as every other entry. Without one, a sealed turn
  /// fails the batch (the cursor stays put) rather than being skipped: a
  /// rebuild that silently left sealed turns out would complete with an
  /// empty Mem0 store for an encrypted account.
  SupabaseMem0RebuildGateway(this._client, {TurnSealer? sealer})
      : _sealer = sealer;

  final SupabaseClient _client;
  final TurnSealer? _sealer;

  @override
  Future<RebuildRequest?> latestRequest() async {
    final row = await _client
        .from('mem0_rebuild_requests')
        .select('requested_at, completed_at')
        .order('requested_at', ascending: false)
        .limit(1)
        .maybeSingle();
    final requested = DateTime.tryParse('${row?['requested_at']}');
    if (requested == null) return null;
    return RebuildRequest(
      requestedAt: requested,
      completedAt: DateTime.tryParse('${row?['completed_at']}'),
    );
  }

  @override
  Future<void> complete(DateTime startedAt) async {
    await _client.rpc('complete_mem0_rebuild',
        params: {'p_started_at': startedAt.toUtc().toIso8601String()});
  }

  @override
  Future<List<RebuildEntry>> entriesAfter(
      RebuildCursor? after, int limit) async {
    var query = _client
        .from('conversation_turns')
        .select('notebook_id, turn_id, text, context_text, spoken_at, enc_v, payload')
        .eq('speaker', 'user');
    if (after != null) {
      final at = after.spokenAt.toUtc().toIso8601String();
      final nb = after.notebookId;
      query = query.or('spoken_at.gt.$at,'
          'and(spoken_at.eq.$at,notebook_id.gt.$nb),'
          'and(spoken_at.eq.$at,notebook_id.eq.$nb,turn_id.gt.${after.entryId})');
    }
    final rows = await query
        .order('spoken_at', ascending: true)
        .order('notebook_id', ascending: true)
        .order('turn_id', ascending: true)
        .limit(limit);
    return [
      for (final row in rows)
        if (await rebuildEntryFromRow(Map<String, dynamic>.from(row), _sealer)
            case final entry?)
          entry,
    ];
  }
}

/// One `conversation_turns` row as a rebuild entry, or null without a
/// readable time. A sealed row (enc_v 1, `text` '') is opened with [sealer]
/// first; without one it throws (see [SupabaseMem0RebuildGateway]).
Future<RebuildEntry?> rebuildEntryFromRow(
    Map<String, dynamic> raw, TurnSealer? sealer) async {
  final notebookId = raw['notebook_id'] as String;
  final row = await openTurnIfSealed(sealer, notebookId, raw);
  final at = DateTime.tryParse('${row['spoken_at']}');
  if (at == null) return null;
  return RebuildEntry(
    notebookId: notebookId,
    entryId: row['turn_id'] as String,
    // context_text: the redaction of forgotten names (the server's for a
    // plaintext row; the sealed payload's own for a sealed one).
    text: (row['context_text'] as String?) ?? (row['text'] as String? ?? ''),
    spokenAt: at.toLocal(),
  );
}

/// A backfill the server refused for good (not signed in, no access).
class _Stop implements Exception {
  const _Stop();
}

/// The server is still erasing this user's Mem0 store (409 erasureOpen): an
/// add now would be wiped, or would race the erasure. Wait and try again.
class _ErasureOpen implements Exception {
  const _ErasureOpen(this.wait);
  final Duration wait;
}

/// How many erasure waits one run sits through before it fails (the runner
/// retries it later, with its own back-off).
const mem0ErasureWaits = 10;

enum Mem0RebuildOutcome {
  /// The flag is off, nobody is signed in, or nothing needs doing.
  idle,

  /// Everything is sent and recorded.
  completed,

  /// A step failed; the position is saved, try again later.
  failed,

  /// Cancelled (sign-out) or refused for good.
  stopped,
}

class Mem0RebuildService {
  Mem0RebuildService({
    required this.gateway,
    required this.store,
    required String baseUrl,
    required Future<String?> Function() accessTokenProvider,
    required String? Function() userId,
    required Future<List<String>?> Function(List<String> texts) dehydrateAll,
    String Function(String text)? redact,
    Future<void> Function()? ensureRedactorLoaded,
    http.Client? client,
    DateTime Function()? clock,
    bool? enabled,
    this.pause = const Duration(milliseconds: 300),
    Future<void> Function(Duration)? delay,
    this.requestTimeout = const Duration(seconds: 60),
  })  : _baseUrl = baseUrl.replaceFirst(RegExp(r'/$'), ''),
        _accessToken = accessTokenProvider,
        _userId = userId,
        _dehydrateAll = dehydrateAll,
        _redact = redact,
        _ensureRedactorLoaded = ensureRedactorLoaded,
        _client = client ?? http.Client(),
        _now = clock ?? DateTime.now,
        _enabled = enabled ?? mem0RecallEnabled,
        _delay = delay ?? Future<void>.delayed;

  final Mem0RebuildGateway gateway;
  final Mem0RebuildStore store;
  final String _baseUrl;
  final Future<String?> Function() _accessToken;
  final String? Function() _userId;
  final Future<List<String>?> Function(List<String>) _dehydrateAll;
  final String Function(String)? _redact;
  final Future<void> Function()? _ensureRedactorLoaded;
  final http.Client _client;
  final DateTime Function() _now;
  final bool _enabled;
  final Future<void> Function(Duration) _delay;

  /// Spacing between batches (rate limit).
  final Duration pause;
  final Duration requestTimeout;

  bool _cancelled = false;
  bool _running = false;

  bool get isRunning => _running;

  /// Stops the run in flight at the next step (sign-out).
  void cancel() => _cancelled = true;

  /// True when a rebuild is flagged on the server, or this account has never
  /// been backfilled on this phone. False with the flag off.
  Future<bool> needed() async {
    if (!_enabled || _baseUrl.isEmpty) return false;
    final owner = _userId();
    if (owner == null) return false;
    final progress = await _progressFor(owner);
    if (!(progress?.backfilled ?? false)) return true;
    // A run that sent everything but could not record it still has work.
    if (progress!.sent) return true;
    final request = await gateway.latestRequest();
    return request != null && request.pending;
  }

  Future<RebuildProgress?> _progressFor(String owner) async {
    final saved = await store.read();
    return saved != null && saved.owner == owner ? saved : null;
  }

  /// One pass. Never throws.
  Future<Mem0RebuildOutcome> run() async {
    if (!_enabled || _baseUrl.isEmpty || _running) {
      return Mem0RebuildOutcome.idle;
    }
    final owner = _userId();
    if (owner == null) return Mem0RebuildOutcome.idle;
    _running = true;
    _cancelled = false;
    try {
      return await _run(owner);
    } on _Stop {
      return Mem0RebuildOutcome.stopped;
    } catch (error) {
      debugPrint('mem0 rebuild: step failed (${error.runtimeType})');
      return _cancelled
          ? Mem0RebuildOutcome.stopped
          : Mem0RebuildOutcome.failed;
    } finally {
      _running = false;
    }
  }

  void _check(String owner) {
    if (_cancelled || _userId() != owner) throw const _Stop();
  }

  /// One pass, waiting out an open erasure. After each wait the progress and
  /// the server flag are read again, so a person erasure that wiped entries
  /// already sent (it re-flags the rebuild) restarts from the first entry.
  Future<Mem0RebuildOutcome> _run(String owner) async {
    for (var waited = 0;; waited++) {
      try {
        return await _runOnce(owner);
      } on _ErasureOpen catch (open) {
        if (waited + 1 >= mem0ErasureWaits) {
          throw StateError('Mem0 erasure still open');
        }
        await _delay(open.wait);
        _check(owner);
      }
    }
  }

  Future<Mem0RebuildOutcome> _runOnce(String owner) async {
    final saved = await _progressFor(owner);
    final request = await gateway.latestRequest();
    final rebuilding = request != null && request.pending;
    final firstTime = !(saved?.backfilled ?? false);
    if (!rebuilding && !firstTime && !(saved?.sent ?? false)) {
      return Mem0RebuildOutcome.idle;
    }

    // A request newer than this run's start means the store was erased after
    // some of the entries went in: start from the first one again.
    final startedAt = saved?.startedAt;
    var progress = saved ?? RebuildProgress(owner: owner);
    if (startedAt == null ||
        (rebuilding && request.requestedAt.isAfter(startedAt))) {
      progress = progress.restarted().copyWith(startedAt: _now());
      await store.write(progress);
    }

    await _ensureRedactorLoaded?.call();
    var cursor = progress.cursor;
    var first = true;
    while (!progress.sent) {
      _check(owner);
      final entries = await gateway.entriesAfter(cursor, mem0BackfillBatchSize);
      if (entries.isEmpty) break;
      if (!first) await _delay(pause);
      first = false;
      _check(owner);
      await _sendBatch(entries);
      final last = entries.last;
      cursor = RebuildCursor(last.spokenAt, last.notebookId, last.entryId);
      progress = progress.copyWith(cursor: cursor);
      await store.write(progress);
      if (entries.length < mem0BackfillBatchSize) break;
    }
    _check(owner);
    progress = progress.copyWith(sent: true);
    await store.write(progress);
    if (rebuilding) await gateway.complete(progress.startedAt!);
    await store.write(RebuildProgress(
      owner: owner,
      backfilled: true,
      startedAt: progress.startedAt,
    ));
    return Mem0RebuildOutcome.completed;
  }

  Future<void> _sendBatch(List<RebuildEntry> entries) async {
    // Forgotten names become "someone" first, then every name a stand-in.
    final redacted = [
      for (final e in entries) _redact == null ? e.text : _redact(e.text),
    ];
    final texts = await _swap(redacted);
    final body = <Map<String, dynamic>>[];
    for (var i = 0; i < entries.length; i++) {
      final text = texts[i];
      if (text == null || text.trim().isEmpty) continue;
      body.add({
        'text': text,
        'spokenAt': isoWithOffset(entries[i].spokenAt),
        'notebookId': entries[i].notebookId,
        'entryId': entries[i].entryId,
      });
    }
    if (body.isEmpty) return;
    // The server skips entries it already holds, so a batch is resent until nothing is deferred or
    // failed. If something is still left, throw: the cursor stays put and the runner retries later.
    for (var attempt = 0; attempt < 4; attempt++) {
      final reply = await _post(body);
      final left =
          ((reply['deferred'] as num?) ?? 0) + ((reply['failed'] as num?) ?? 0);
      if (left == 0) return;
    }
    throw StateError('backfill left entries unsent');
  }

  /// Stand-in text per entry; null for one that can't be swapped safely
  /// (never sent as it is).
  Future<List<String?>> _swap(List<String> texts) async {
    try {
      final all = await _dehydrateAll(texts);
      if (all == null) throw const _Stop(); // nobody signed in
      return all;
    } on PseudonymSwapFailed {
      final out = <String?>[];
      for (final text in texts) {
        try {
          final one = await _dehydrateAll([text]);
          out.add(one?.single);
        } on PseudonymSwapFailed {
          out.add(null);
        }
      }
      return out;
    }
  }

  Future<Map<String, dynamic>> _post(List<Map<String, dynamic>> entries) async {
    final token = await _accessToken();
    if (token == null || token.isEmpty) throw const _Stop();
    final response = await _client
        .post(
          Uri.parse('$_baseUrl/v1/memory/backfill'),
          headers: {
            'authorization': 'Bearer $token',
            'content-type': 'application/json',
          },
          body: jsonEncode({'entries': entries}),
        )
        .timeout(requestTimeout);
    if (response.statusCode == 401 || response.statusCode == 403) {
      throw const _Stop();
    }
    if (response.statusCode == 409) {
      Object? decoded;
      try {
        decoded = jsonDecode(response.body);
      } on FormatException {
        decoded = null;
      }
      if (decoded is Map && decoded['code'] == 'erasureOpen') {
        final ms = decoded['retryAfterMs'];
        throw _ErasureOpen(Duration(
            milliseconds: ms is num && ms > 0 ? ms.toInt().clamp(1000, 300000) : 30000));
      }
    }
    if (response.statusCode != 200) {
      throw StateError('backfill answered ${response.statusCode}');
    }
    try {
      final decoded = jsonDecode(response.body);
      return decoded is Map<String, dynamic> ? decoded : const {};
    } on FormatException {
      return const {};
    }
  }
}

/// Runs [Mem0RebuildService] in the background after launch or resume:
/// one run at a time, retried with a growing wait, stopped at sign-out.
class Mem0RebuildRunner {
  Mem0RebuildRunner(
    this._service, {
    Future<void> Function(Duration)? delay,
    this.maxAttempts = 5,
    this.firstBackoff = const Duration(seconds: 30),
    this.maxBackoff = const Duration(minutes: 10),
  }) : _delay = delay ?? Future<void>.delayed;

  final Mem0RebuildService _service;
  final Future<void> Function(Duration) _delay;
  final int maxAttempts;
  final Duration firstBackoff;
  final Duration maxBackoff;

  Future<void>? _current;
  bool _stopped = false;

  /// The run in flight (tests wait on it).
  Future<void>? get current => _current;

  /// Starts a run unless one is going. Never waits, never throws.
  void request() {
    if (_current != null) return;
    _stopped = false;
    _current = _loop().whenComplete(() => _current = null);
  }

  /// The account left: stop at the next step and stop retrying.
  void stop() {
    _stopped = true;
    _service.cancel();
  }

  Future<void> _loop() async {
    var wait = firstBackoff;
    for (var attempt = 0; attempt < maxAttempts && !_stopped; attempt++) {
      final outcome = await _service.run();
      if (outcome != Mem0RebuildOutcome.failed) return;
      await _delay(wait);
      wait = wait * 2 > maxBackoff ? maxBackoff : wait * 2;
    }
  }
}
