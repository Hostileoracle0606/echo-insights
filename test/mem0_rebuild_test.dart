import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lumen/services/mem0_rebuild_service.dart';
import 'package:lumen/services/pseudonym_service.dart' show PseudonymSwapFailed;
import 'package:lumen/services/transcript_store.dart' show TurnSealer;

class _Store implements Mem0RebuildStore {
  RebuildProgress? saved;
  @override
  Future<RebuildProgress?> read() async => saved;
  @override
  Future<void> write(RebuildProgress p) async => saved = p;
  @override
  Future<void> clear() async => saved = null;
}

class _Gateway implements Mem0RebuildGateway {
  _Gateway(this.entries, {this.request});
  final List<RebuildEntry> entries;
  RebuildRequest? request;
  final completed = <DateTime>[];

  @override
  Future<RebuildRequest?> latestRequest() async => request;
  @override
  Future<void> complete(DateTime startedAt) async => completed.add(startedAt);
  @override
  Future<List<RebuildEntry>> entriesAfter(
      RebuildCursor? after, int limit) async {
    final sorted = [...entries]
      ..sort((a, b) => a.spokenAt.compareTo(b.spokenAt));
    return [
      for (final e in sorted)
        if (after == null || e.spokenAt.isAfter(after.spokenAt)) e
    ].take(limit).toList();
  }
}

RebuildEntry _entry(int i, [String? text]) => RebuildEntry(
      notebookId: 'nb',
      entryId: 't$i',
      text: text ?? 'entry $i',
      spokenAt: DateTime.utc(2026, 1, 1).add(Duration(minutes: i)),
    );

class _FakeTurnSealer implements TurnSealer {
  final opened = <String>[];

  @override
  Future<Map<String, dynamic>> openTurnRow(
      String notebookId, Map<String, dynamic> row) async {
    opened.add('${row['turn_id']}');
    return {'text': 'sealed words', 'contextText': null};
  }

  @override
  Future<Map<String, dynamic>> sealTurnRow({
    required String notebookId,
    required String turnId,
    required Map<String, dynamic> payload,
  }) =>
      throw UnimplementedError();
}

void main() {
  group('rebuild rows under encryption (PR #62)', () {
    Map<String, dynamic> row(String id, {int enc = 0, String text = 'plain'}) => {
          'notebook_id': 'nb',
          'turn_id': id,
          'text': enc == 1 ? '' : text,
          'context_text': null,
          'spoken_at': '2026-12-01T10:00:00Z',
          'enc_v': enc,
          'payload': enc == 1 ? '\\x01' : null,
        };

    test('a sealed turn is opened on the phone, a plaintext one read as is',
        () async {
      final sealer = _FakeTurnSealer();
      final sealed = await rebuildEntryFromRow(row('t1', enc: 1), sealer);
      final plain = await rebuildEntryFromRow(row('t2'), sealer);
      expect(sealed!.text, 'sealed words');
      expect(sealed.entryId, 't1');
      expect(plain!.text, 'plain');
      expect(sealer.opened, ['t1']);
    });

    test('a sealed turn without the phone\'s key fails, never sends empty',
        () async {
      expect(() => rebuildEntryFromRow(row('t1', enc: 1), null),
          throwsA(isA<StateError>()));
    });
  });

  final started = DateTime.utc(2026, 12, 11, 9);
  late _Store store;
  late List<List<Map<String, dynamic>>> sent;
  late List<String> bodies;
  var failAt = -1; // fail the nth request (0-based)
  var deferReplies = 0; // answer this many requests with entries left over
  var erasureReplies = 0; // answer this many requests with 409 erasureOpen
  void Function()? onErasureReply;
  late List<Duration> waits;
  String? user;
  var calls = 0;

  setUp(() {
    store = _Store();
    sent = [];
    bodies = [];
    failAt = -1;
    deferReplies = 0;
    erasureReplies = 0;
    onErasureReply = null;
    waits = [];
    user = 'u1';
    calls = 0;
  });

  Mem0RebuildService service(_Gateway g,
          {bool enabled = true,
          Future<List<String>?> Function(List<String>)? dehydrate,
          String Function(String)? redact}) =>
      Mem0RebuildService(
        gateway: g,
        store: store,
        baseUrl: 'https://rt.example/',
        accessTokenProvider: () async => 'tok',
        userId: () => user,
        dehydrateAll: dehydrate ??
            (texts) async =>
                [for (final t in texts) t.replaceAll('Maria', 'Ava')],
        redact: redact,
        enabled: enabled,
        clock: () => started,
        pause: Duration.zero,
        delay: (d) async => waits.add(d),
        client: MockClient((r) async {
          final n = calls++;
          bodies.add(r.body);
          expect(r.url.toString(), 'https://rt.example/v1/memory/backfill');
          expect(r.headers['authorization'], 'Bearer tok');
          if (n == failAt) return http.Response('boom', 500);
          if (erasureReplies > 0) {
            erasureReplies--;
            onErasureReply?.call();
            return http.Response(
                jsonEncode({
                  'status': 'rejected',
                  'code': 'erasureOpen',
                  'retryAfterMs': 5000
                }),
                409);
          }
          sent.add([
            for (final e in (jsonDecode(r.body)['entries'] as List))
              (e as Map).cast<String, dynamic>()
          ]);
          if (deferReplies > 0) {
            deferReplies--;
            return http.Response(
                jsonEncode(
                    {'added': 1, 'skipped': 0, 'failed': 0, 'deferred': 3}),
                200);
          }
          return http.Response(jsonEncode({'added': 1, 'skipped': 0}), 200);
        }),
      );

  test('flag off does nothing', () async {
    final g = _Gateway([_entry(1)]);
    final s = service(g, enabled: false);
    expect(await s.needed(), isFalse);
    expect(await s.run(), Mem0RebuildOutcome.idle);
    expect(calls, 0);
  });

  test('needed: first time, flagged rebuild, and neither', () async {
    final g = _Gateway([_entry(1)]);
    expect(await service(g).needed(), isTrue); // no marker
    store.saved = const RebuildProgress(owner: 'u1', backfilled: true);
    expect(await service(g).needed(), isFalse);
    g.request = RebuildRequest(requestedAt: started);
    expect(await service(g).needed(), isTrue);
    g.request = RebuildRequest(requestedAt: started, completedAt: started);
    expect(await service(g).needed(), isFalse);
    store.saved = const RebuildProgress(owner: 'other', backfilled: true);
    expect(await service(g).needed(), isTrue); // another account's marker
  });

  test('batches of 10, oldest first, marker stored, nothing to complete',
      () async {
    final g = _Gateway([for (var i = 120; i >= 1; i--) _entry(i)]);
    final s = service(g);
    expect(await s.run(), Mem0RebuildOutcome.completed);
    expect(sent.map((b) => b.length), List.filled(12, 10));
    final ids = [
      for (final b in sent)
        for (final e in b) e['entryId']
    ];
    expect(ids, [for (var i = 1; i <= 120; i++) 't$i']);
    expect(sent.first.first.keys.toSet(),
        {'text', 'spokenAt', 'notebookId', 'entryId'});
    expect(sent.first.first['spokenAt'], matches(r'[+-]\d\d:\d\d$'));
    expect(store.saved!.backfilled, isTrue);
    expect(g.completed, isEmpty);
    expect(await s.needed(), isFalse);
    expect(await s.run(), Mem0RebuildOutcome.idle);
  });

  test('only stand-ins are sent', () async {
    final g = _Gateway([_entry(1, 'Maria came by'), _entry(2, 'met Maria')]);
    await service(g).run();
    expect(bodies.join(), isNot(contains('Maria')));
    expect(bodies.join(), contains('Ava came by'));
  });

  test('an entry that fails its round trip is dropped, never sent raw',
      () async {
    final g = _Gateway([_entry(1, 'Maria one'), _entry(2, 'fine')]);
    final s = service(g, dehydrate: (texts) async {
      if (texts.any((t) => t.contains('Maria'))) {
        throw const PseudonymSwapFailed();
      }
      return texts;
    });
    expect(await s.run(), Mem0RebuildOutcome.completed);
    expect(bodies.join(), isNot(contains('Maria')));
    expect([for (final e in sent.single) e['entryId']], ['t2']);
  });

  test('resumes after a failed batch without resending earlier ones', () async {
    final g = _Gateway([for (var i = 1; i <= 120; i++) _entry(i)]);
    failAt = 1;
    final s = service(g);
    expect(await s.run(), Mem0RebuildOutcome.failed);
    expect(sent.length, 1);
    expect(store.saved!.cursor!.entryId, 't10');
    expect(store.saved!.backfilled, isFalse);
    expect(await s.run(), Mem0RebuildOutcome.completed);
    final ids = [
      for (final b in sent)
        for (final e in b) e['entryId']
    ];
    expect(ids, [for (var i = 1; i <= 120; i++) 't$i']);
    expect(store.saved!.backfilled, isTrue);
  });

  test('a batch the server only partly added is sent again before moving on',
      () async {
    final g = _Gateway([for (var i = 1; i <= 3; i++) _entry(i)]);
    deferReplies = 1;
    expect(await service(g).run(), Mem0RebuildOutcome.completed);
    expect(sent.length, 2, reason: 'the deferred batch is resent');
    expect(sent[1].map((e) => e['entryId']), ['t1', 't2', 't3']);
  });

  test('a batch still left over after retries is not skipped', () async {
    final g = _Gateway([for (var i = 1; i <= 3; i++) _entry(i)]);
    deferReplies = 99;
    expect(await service(g).run(), Mem0RebuildOutcome.failed);
    expect(store.saved?.cursor, isNull,
        reason: 'the cursor never moves past unsent entries');
  });

  test('a flagged rebuild completes with the start time, from the start',
      () async {
    store.saved = RebuildProgress(
      owner: 'u1',
      backfilled: true,
      startedAt: started.subtract(const Duration(days: 3)),
    );
    final g = _Gateway([_entry(1), _entry(2)],
        request: RebuildRequest(
            requestedAt: started.subtract(const Duration(hours: 1))));
    expect(await service(g).run(), Mem0RebuildOutcome.completed);
    expect(sent.single.length, 2);
    expect(g.completed, [started]);
  });

  test('a request arriving mid-run restarts from the first entry', () async {
    store.saved = RebuildProgress(
      owner: 'u1',
      startedAt: started.subtract(const Duration(hours: 2)),
      cursor: RebuildCursor(_entry(1).spokenAt, 'nb', 't1'),
    );
    final g = _Gateway([_entry(1), _entry(2)],
        request: RebuildRequest(
            requestedAt: started.subtract(const Duration(hours: 1))));
    await service(g).run();
    expect([for (final e in sent.single) e['entryId']], ['t1', 't2']);
    expect(g.completed, [started]);
  });

  test('an open erasure: the phone waits as told and sends the batch again',
      () async {
    final g = _Gateway([_entry(1), _entry(2)]);
    erasureReplies = 2;
    expect(await service(g).run(), Mem0RebuildOutcome.completed);
    expect(waits.where((d) => d == const Duration(seconds: 5)), hasLength(2));
    expect([for (final e in sent.single) e['entryId']], ['t1', 't2']);
  });

  test('a person erasure queued mid-run (rebuild re-flagged) restarts from '
      'the first entry after the wait', () async {
    final g = _Gateway([for (var i = 1; i <= 12; i++) _entry(i)],
        request: RebuildRequest(
            requestedAt: started.subtract(const Duration(hours: 1))));
    // Batch 1 goes in; then a Forget queues an erasure (which will wipe it)
    // and re-flags the rebuild after this run started.
    var first = true;
    onErasureReply = () {
      g.request = RebuildRequest(
          requestedAt: started.add(const Duration(minutes: 1)));
    };
    final s = Mem0RebuildService(
      gateway: g,
      store: store,
      baseUrl: 'https://rt.example/',
      accessTokenProvider: () async => 'tok',
      userId: () => user,
      dehydrateAll: (texts) async => texts,
      enabled: true,
      clock: () => first ? started : started.add(const Duration(minutes: 2)),
      pause: Duration.zero,
      delay: (d) async {
        waits.add(d);
        first = false;
      },
      client: MockClient((r) async {
        final n = calls++;
        if (n == 1) {
          onErasureReply!();
          return http.Response(
              jsonEncode({'status': 'rejected', 'code': 'erasureOpen'}), 409);
        }
        sent.add([
          for (final e in (jsonDecode(r.body)['entries'] as List))
            (e as Map).cast<String, dynamic>()
        ]);
        return http.Response(jsonEncode({'added': 1}), 200);
      }),
    );
    expect(await s.run(), Mem0RebuildOutcome.completed);
    expect([for (final b in sent) b.first['entryId']], ['t1', 't1', 't11']);
    expect(g.completed, [started.add(const Duration(minutes: 2))]);
  });

  test('an erasure that stays open fails the run, to be retried later',
      () async {
    final g = _Gateway([_entry(1)]);
    erasureReplies = 1000;
    expect(await service(g).run(), Mem0RebuildOutcome.failed);
    expect(sent, isEmpty);
    expect(g.completed, isEmpty);
  });

  test('forgotten names are redacted before they are sent', () async {
    final g = _Gateway([_entry(1, 'Dana called'), _entry(2, 'ok')]);
    await service(g, redact: (t) => t.replaceAll('Dana', 'someone')).run();
    expect(bodies.join(), isNot(contains('Dana')));
    expect(bodies.join(), contains('someone called'));
  });

  test('signed out: sends nothing and stops', () async {
    final g = _Gateway([_entry(1)]);
    user = null;
    expect(await service(g).run(), Mem0RebuildOutcome.idle);
    final s = service(g, dehydrate: (_) async => null);
    user = 'u1';
    expect(await s.run(), Mem0RebuildOutcome.stopped);
    expect(calls, 0);
  });

  test('runner retries a failure after a wait', () async {
    final g = _Gateway([_entry(1)]);
    failAt = 0;
    final waits = <Duration>[];
    final r = Mem0RebuildRunner(service(g), delay: (d) async => waits.add(d));
    r.request();
    await r.current;
    expect(waits, [const Duration(seconds: 30)]);
    expect(store.saved!.backfilled, isTrue);
  });
}
