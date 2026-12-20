import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/logic/cross_session_memory.dart';
import 'package:lumen/logic/forget_redaction.dart';
import 'package:lumen/logic/turn_state.dart'
    show ConversationTurn, DurableStage, FinalizedTurn, Speaker;
import 'package:lumen/models/entity.dart';
import 'package:lumen/models/graph_patch.dart';
import 'package:lumen/models/journal_state.dart';
import 'package:lumen/services/extract_graph_service.dart';
import 'package:lumen/services/headless_turn_finisher.dart';
import 'package:lumen/services/key_errors.dart';
import 'package:lumen/services/notebook_commit_service.dart';
import 'package:lumen/services/turn_journal_service.dart';

const _notebook = 'notebook-1';

FinalizedTurn _turn({
  String turnId = 'turn-1',
  String requestId = 'request-1',
  Speaker speaker = Speaker.user,
  String transcript = 'I work at Acme with Maya.',
  DurableStage stage = DurableStage.finalRecorded,
  Map<String, dynamic>? extraction,
  int? baseRevision,
}) =>
    FinalizedTurn(
      turnId: turnId,
      sessionId: 'session-1',
      notebookId: _notebook,
      speaker: speaker,
      transcript: transcript,
      transcriptVersion: 1,
      transcriptHash: 'hash-$turnId',
      extractorVersion: 'extractor-1',
      generation: 1,
      commitRequestId: requestId,
      stage: stage,
      extraction: extraction,
      baseRevision: baseRevision,
      finalizedAt: '2026-11-16T09:00:00.000Z',
    );

const _acme = GraphPatch(
  entities: [EntityPatch(name: 'Acme', type: EntityType.organization)],
  relations: [],
  supersedes: [],
);

/// A commit_notebook stand-in with the server's ledger rules: a request id
/// seen before replays its stored result when the change is identical and
/// is refused when it is not; a stale revision is a conflict and writes
/// nothing.
class _FakeServer {
  int revision = 3;
  final List<Map<String, dynamic>> applied = [];
  final Map<String, (String, CommitOutcome)> _ledger = {};
  int commitCalls = 0;
  int snapshotLoads = 0;
  bool loseNextResponse = false;
  bool missing = false;

  /// commit_notebook answers notFound although the snapshot still reads.
  bool commitNotFound = false;

  /// commit_notebook answers commitFailed.
  bool failCommits = false;

  /// Runs before each commit is judged: another device writing meanwhile.
  void Function()? beforeCommit;

  Future<CommitOutcome> commit({
    required String notebookId,
    required int expectedRevision,
    required String requestId,
    required NotebookChange change,
  }) async {
    commitCalls += 1;
    beforeCommit?.call();
    if (missing || commitNotFound) {
      return const CommitRejected(code: 'notFound');
    }
    if (failCommits) return const CommitRejected(code: 'commitFailed');
    final hash = jsonEncode(change.toJson());
    final seen = _ledger[requestId];
    if (seen != null) {
      if (seen.$1 != hash) return const CommitRejected(code: 'requestIdReused');
      return seen.$2;
    }
    if (expectedRevision != revision) {
      return CommitConflict(currentRevision: revision);
    }
    revision += 1;
    applied.add(change.toJson());
    final outcome = CommitCommitted(
      requestId: requestId,
      revision: revision,
      entryId: 'server-entry-$revision',
    );
    _ledger[requestId] = (hash, outcome);
    if (loseNextResponse) {
      loseNextResponse = false;
      throw const SocketException('connection lost after commit');
    }
    return outcome;
  }

  Future<NotebookSnapshot?> snapshot(String notebookId) async {
    snapshotLoads += 1;
    if (missing) return null;
    return NotebookSnapshot(
      notebookId: notebookId,
      revision: revision,
      state: JournalState.empty(),
    );
  }
}

class _FakeExtractor {
  final List<HeadlessExtraction> calls = [];
  Object? failWith;

  Future<GraphPatch> call(HeadlessExtraction request) async {
    calls.add(request);
    final failure = failWith;
    if (failure != null) throw failure;
    return _acme;
  }
}

void main() {
  late Directory directory;
  late TurnJournalService journal;
  late _FakeServer server;
  late _FakeExtractor extractor;
  late HeadlessTurnFinisher finisher;

  // A fresh instance is what a relaunch gets: nothing but the journal.
  HeadlessTurnFinisher build({
    TurnRedaction redaction = TurnRedaction.none,
    Future<void> Function(String, ConversationTurn)? saveTranscript,
    Future<bool> Function(String, String)? hasPendingSealed,
    Future<EarlierMemory?> Function()? loadEarlier,
  }) =>
      HeadlessTurnFinisher(
        journal: journal,
        commit: server.commit,
        loadSnapshot: server.snapshot,
        extract: extractor.call,
        redaction: redaction,
        saveTranscript: saveTranscript,
        hasPendingSealed: hasPendingSealed,
        loadEarlier: loadEarlier,
      );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('lumen-finisher-');
    journal = TurnJournalService(directoryProvider: () async => directory);
    server = _FakeServer();
    extractor = _FakeExtractor();
    finisher = build();
  });

  tearDown(() async {
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  group('earlier-session memory (LM-130) in catch-up', () {
    final austin = EarlierMemory.fromJson({
      'entities': [
        {'id': 'maya', 'name': 'Maya', 'type': 'person'},
        {'id': 'austin', 'name': 'Austin', 'type': 'place'},
      ],
      'relations': [
        {'id': 'maya__lives_in__austin', 'source': 'maya', 'target': 'austin',
         'label': 'lives_in'},
      ],
    });
    final move = GraphPatch.fromJson({
      'entities': [
        {'name': 'Maya', 'type': 'other'},
        {'name': 'Dayton', 'type': 'place'},
      ],
      'relations': [
        {'source': 'Maya', 'target': 'Dayton', 'label': 'lives_in'},
      ],
      'supersedes': ['maya__lives_in__austin'],
    });

    test('a checkpointed supersede of an earlier relation reaches the commit, '
        'with the known entity and its ends', () async {
      var loads = 0;
      finisher = build(loadEarlier: () async {
        loads += 1;
        return austin;
      });
      await journal.persistTurn(_turn(
          transcript: 'Maya moved to Dayton.',
          stage: DurableStage.extracted,
          extraction: move.toJson()));
      final result = await finisher.finishNotebook(_notebook);
      expect(result.committedTurnIds, ['turn-1']);
      final change = server.applied.single;
      final relations = {
        for (final r in change['relations'] as List) (r as Map)['id']: r,
      };
      expect(relations['maya__lives_in__austin']!['supersededAt'], isNotNull);
      expect(relations['maya__lives_in__dayton']!['supersededAt'], isNull);
      final entities = {
        for (final e in change['entities'] as List) (e as Map)['id']: e,
      };
      expect(entities.keys, containsAll(['maya', 'austin', 'dayton']));
      expect(entities['maya']!['type'], 'person', reason: 'the known type');
      expect(loads, 1);
    });

    test('earlier memory that cannot be loaded keeps a turn with a supersede '
        'for a retry, not dropping the correction', () async {
      finisher = build(loadEarlier: () async => null);
      await journal.persistTurn(_turn(
          transcript: 'Maya moved to Dayton.',
          stage: DurableStage.extracted,
          extraction: move.toJson()));
      final result = await finisher.finishNotebook(_notebook);
      expect(result.deferredTurnId, 'turn-1');
      expect(server.commitCalls, 0);
      expect(await journal.listNotebookIdsWithTurns(), [_notebook]);

      // The next run loads it and commits the correction.
      finisher = build(loadEarlier: () async => austin);
      final retried = await finisher.finishNotebook(_notebook);
      expect(retried.committedTurnIds, ['turn-1']);
      expect(jsonEncode(server.applied.single), contains('maya__lives_in__austin'));
    });

    test('a memory that stays unavailable defers the turn at most maxAttempts '
        'runs, then commits it with the unresolved supersede dropped', () async {
      await journal.persistTurn(_turn(
          transcript: 'Maya moved to Dayton.',
          stage: DurableStage.extracted,
          extraction: move.toJson()));
      await journal.persistTurn(_turn(turnId: 'turn-2', requestId: 'request-2'));
      for (var run = 1; run < HeadlessTurnFinisher.maxAttempts; run++) {
        finisher = build(loadEarlier: () async => null);
        final result = await finisher.finishNotebook(_notebook);
        expect(result.deferredTurnId, 'turn-1', reason: 'run $run');
        expect(server.commitCalls, 0);
        final kept = (await journal.loadCheckpoints(_notebook)).first;
        expect(kept.earlierMemoryAttempts, run);
      }
      finisher = build(loadEarlier: () async => null);
      final last = await finisher.finishNotebook(_notebook);
      expect(last.committedTurnIds, ['turn-1', 'turn-2'],
          reason: 'the notebook is not stranded');
      final text = jsonEncode(server.applied.first);
      expect(text, isNot(contains('maya__lives_in__austin')));
      expect(text, contains('Dayton'), reason: 'the rest of the patch is kept');
    });

    test('recovery before the limit commits the correction', () async {
      await journal.persistTurn(_turn(
          transcript: 'Maya moved to Dayton.',
          stage: DurableStage.extracted,
          extraction: move.toJson()));
      for (var run = 1; run < HeadlessTurnFinisher.maxAttempts; run++) {
        finisher = build(loadEarlier: () async => null);
        expect((await finisher.finishNotebook(_notebook)).deferredTurnId,
            'turn-1');
      }
      finisher = build(loadEarlier: () async => austin);
      final result = await finisher.finishNotebook(_notebook);
      expect(result.committedTurnIds, ['turn-1']);
      final relations = {
        for (final r in server.applied.single['relations'] as List)
          (r as Map)['id']: r,
      };
      expect(relations['maya__lives_in__austin']!['supersededAt'], isNotNull);
    });

    test('without a supersede, a turn commits even when the memory is unavailable',
        () async {
      finisher = build(loadEarlier: () async => null);
      await journal.persistTurn(_turn());
      final result = await finisher.finishNotebook(_notebook);
      expect(result.committedTurnIds, ['turn-1']);
    });

    test('a forgotten person in the earlier memory is never declared', () async {
      finisher = build(
        loadEarlier: () async => austin,
        redaction:
            TurnRedaction.of(ForgetRedactor()..add('austin', ['Austin'])),
      );
      await journal.persistTurn(_turn(
          transcript: 'Maya moved to Dayton.',
          stage: DurableStage.extracted,
          extraction: move.toJson()));
      final result = await finisher.finishNotebook(_notebook);
      expect(result.committedTurnIds, ['turn-1']);
      final text = jsonEncode(server.applied.single);
      expect(text, isNot(contains('austin')));
      expect(text, isNot(contains('Austin')));
    });
  });

  group('transcript (conversation_turns) for the card and brief', () {
    test('a journalled turn is saved to the transcript before it commits',
        () async {
      final saved = <(String, ConversationTurn)>[];
      final order = <String>[];
      finisher = build(saveTranscript: (nb, t) async {
        order.add('save');
        saved.add((nb, t));
      });
      await journal.persistTurn(_turn());
      final result = await finisher.finishNotebook(_notebook);

      expect(result.committedTurnIds, ['turn-1']);
      expect(saved, hasLength(1));
      expect(saved.single.$1, _notebook);
      expect(saved.single.$2.turnId, 'turn-1');
      expect(saved.single.$2.text, 'I work at Acme with Maya.');
      expect(saved.single.$2.role, Speaker.user);
      expect(order, ['save']);
    });

    test('the transcript is redacted before it is saved (a name of two or '
        'more words): a late catch-up does not write it back', () async {
      final saved = <ConversationTurn>[];
      finisher = build(
        redaction:
            TurnRedaction.of(ForgetRedactor()..add('maya-chen', ['Maya Chen'])),
        saveTranscript: (nb, t) async => saved.add(t),
      );
      await journal.persistTurn(_turn(transcript: 'I work at Acme with Maya Chen.'));
      await finisher.finishNotebook(_notebook);
      expect(saved.single.text, 'I work at Acme with someone.');
    });

    test('a one-word name is not erased from saved words (R34)', () async {
      final saved = <ConversationTurn>[];
      finisher = build(
        redaction: TurnRedaction.of(ForgetRedactor()..add('maya', ['Maya'])),
        saveTranscript: (nb, t) async => saved.add(t),
      );
      await journal.persistTurn(_turn());
      await finisher.finishNotebook(_notebook);
      expect(saved.single.text, 'I work at Acme with Maya.');
    });

    test('a phone that needs the recovery phrase is not a network failure: the '
        'run is told, and the turn stays in the journal', () async {
      finisher = build(saveTranscript: (_, __) async {
        throw const KeysMissingException();
      });
      await journal.persistTurn(_turn());
      await expectLater(finisher.finishNotebook(_notebook),
          throwsA(isA<KeysMissingException>()));
      expect(server.commitCalls, 0);
      expect(await journal.listNotebookIdsWithTurns(), [_notebook]);
    });

    test('a failed transcript save leaves the turn for later, uncommitted',
        () async {
      finisher = build(saveTranscript: (_, __) async {
        throw const SocketException('offline');
      });
      await journal.persistTurn(_turn());
      final result = await finisher.finishNotebook(_notebook);

      expect(result.committedTurnIds, isEmpty);
      expect(result.deferredTurnId, 'turn-1');
      expect(server.commitCalls, 0);
      expect(await journal.listNotebookIdsWithTurns(), [_notebook]);
    });
  });

  group('(a) a prepared commit', () {
    late FinalizedTurn pending;
    late PreparedTurnCommit prepared;

    setUp(() async {
      pending = _turn(
        stage: DurableStage.commitPending,
        extraction: _acme.toJson(),
        baseRevision: 3,
      );
      prepared = PreparedTurnCommit(
        expectedRevision: 3,
        change: ApplyTurnChange(
          entryText: pending.transcript,
          entryEntityIds: const ['acme'],
          entryRelationIds: const [],
          entities: [
            Entity(
              id: 'acme',
              name: 'Acme',
              type: EntityType.organization,
              metadata: const {},
              mentions: 1,
              firstSeen: DateTime.utc(2026, 11, 16),
              lastSeen: DateTime.utc(2026, 11, 16),
            ),
          ],
          relations: const [],
        ),
        entryId: 'local-entry',
      );
      await journal.persistPreparedCommit(
          turn: pending, preparedCommit: prepared);
    });

    test('is sent as it was, with its request id, and then forgotten',
        () async {
      final result = await finisher.finishNotebook(_notebook);

      expect(result.committedTurnIds, ['turn-1']);
      expect(result.done, isTrue);
      expect(result.revision, 4);
      expect(server.applied.single, prepared.change.toJson());
      expect(server.snapshotLoads, 0, reason: 'no merge needed');
      expect(extractor.calls, isEmpty);
      expect(await journal.loadCheckpoints(_notebook), isEmpty);
    });

    test('one that names a person forgotten since is dropped and merged again, '
        'redacted, and its journal copy is replaced', () async {
      final named = _turn(
        transcript: 'I work at Acme with Maya Chen.',
        stage: DurableStage.commitPending,
        extraction: _acme.toJson(),
        baseRevision: 3,
      );
      await journal.forgetNotebook(_notebook);
      await journal.persistTurn(named);
      await journal.persistPreparedCommit(
        turn: named,
        preparedCommit: PreparedTurnCommit(
          expectedRevision: 3,
          change: prepared.change.copyWith(entryText: named.transcript),
          entryId: 'local-entry',
        ),
      );
      finisher = build(
        redaction:
            TurnRedaction.of(ForgetRedactor()..add('maya-chen', ['Maya Chen'])),
      );
      final result = await finisher.finishNotebook(_notebook);

      expect(result.committedTurnIds, ['turn-1']);
      expect(server.snapshotLoads, 1, reason: 'merged again, not sent as it was');
      final sent = server.applied.single;
      expect((sent['entry'] as Map)['text'], 'I work at Acme with someone.');
      expect(await journal.loadCheckpoints(_notebook), isEmpty);
    });

    test('one that names a forgotten person but whose sealed bytes already wait '
        'is sent as it was (a retry replays identical bytes)', () async {
      final named = _turn(
        transcript: 'I work at Acme with Maya Chen.',
        stage: DurableStage.commitPending,
        extraction: _acme.toJson(),
        baseRevision: 3,
      );
      await journal.forgetNotebook(_notebook);
      await journal.persistTurn(named);
      await journal.persistPreparedCommit(
        turn: named,
        preparedCommit: PreparedTurnCommit(
          expectedRevision: 3,
          change: prepared.change.copyWith(entryText: named.transcript),
          entryId: 'local-entry',
        ),
      );
      finisher = build(
        redaction:
            TurnRedaction.of(ForgetRedactor()..add('maya-chen', ['Maya Chen'])),
        hasPendingSealed: (nb, req) async => true,
      );
      final result = await finisher.finishNotebook(_notebook);
      expect(result.committedTurnIds, ['turn-1']);
      expect(server.snapshotLoads, 0, reason: 'not merged again');
      expect((server.applied.single['entry'] as Map)['text'], named.transcript);
    });

    test('sent twice under the same request id makes one commit', () async {
      server.loseNextResponse = true;
      final first = await finisher.finishNotebook(_notebook);
      expect(first.deferredTurnId, 'turn-1');
      expect(await journal.loadCheckpoints(_notebook), hasLength(1),
          reason: 'an unknown outcome keeps the turn');

      final second = await finisher.finishNotebook(_notebook);

      expect(second.committedTurnIds, ['turn-1']);
      expect(server.commitCalls, 2);
      expect(server.applied, hasLength(1), reason: 'the ledger replayed it');
      expect(await journal.loadCheckpoints(_notebook), isEmpty);
    });

    test('a conflict reloads the snapshot and rebases once', () async {
      server.revision = 5; // another device wrote twice meanwhile

      final result = await finisher.finishNotebook(_notebook);

      expect(result.committedTurnIds, ['turn-1']);
      expect(server.snapshotLoads, 1);
      expect(server.applied, hasLength(1));
      final change = server.applied.single;
      expect((change['entry'] as Map)['text'], pending.transcript);
      // MVP: memory is readable on the server, so an entity's id is the slug
      // of its name again (user_entities merges a person across notebooks by id).
      final acmeId = ((change['entities'] as List).single as Map)['id'];
      expect(acmeId, 'acme');
      expect((change['entry'] as Map)['entityIds'], [acmeId]);
      // The entry is linked to its turn, so deleting it can erase that
      // turn's Mem0 memories.
      expect((change['entry'] as Map)['turnId'], 'turn-1');
      expect(server.revision, 6);
      expect(await journal.loadCheckpoints(_notebook), isEmpty);
    });

    test('a second conflict leaves the turn for the next catch-up', () async {
      server.beforeCommit = () => server.revision += 1;

      final result = await finisher.finishNotebook(_notebook);

      expect(result.done, isFalse);
      expect(result.deferredTurnId, 'turn-1');
      expect(server.commitCalls, 2, reason: 'one rebase, then stop');
      expect(server.applied, isEmpty);
      final kept = await journal.loadCheckpoints(_notebook);
      expect(kept.single.turn.commitRequestId, 'request-1');
    });

    test('a refused request id is dropped, as the open notebook does',
        () async {
      // The id already committed different content (the live session got
      // there first with its own envelope).
      await server.commit(
        notebookId: _notebook,
        expectedRevision: 3,
        requestId: 'request-1',
        change: const ApplyTurnChange(
          entryText: 'other',
          entryEntityIds: [],
          entryRelationIds: [],
          entities: [],
          relations: [],
        ),
      );

      final result = await finisher.finishNotebook(_notebook);

      expect(result.rejectedTurnIds, ['turn-1']);
      expect(result.done, isTrue);
      expect(await journal.loadCheckpoints(_notebook), isEmpty);
    });

    test('a notebook the server does not find keeps its turn', () async {
      server.missing = true;

      final result = await finisher.finishNotebook(_notebook);

      expect(result.deferredTurnId, 'turn-1');
      expect(result.notFound, isTrue);
      expect(server.commitCalls, 1);
      expect(await journal.loadCheckpoints(_notebook), hasLength(1),
          reason: 'it may belong to another account on this phone');

      // The rest of this run skips it: no further server calls.
      final again = await finisher.finishNotebook(_notebook);
      expect(again.notFound, isTrue);
      expect(server.commitCalls, 1);
      expect(server.snapshotLoads, 0);

      // The next run tries once more, and still keeps it.
      final nextRun = await build().finishNotebook(_notebook);
      expect(nextRun.notFound, isTrue);
      expect(server.commitCalls, 2);
      expect(await journal.loadCheckpoints(_notebook), hasLength(1));
    });

    test('notFound from the commit alone keeps the turn too', () async {
      server.commitNotFound = true;

      final result = await finisher.finishNotebook(_notebook);

      expect(result.deferredTurnId, 'turn-1');
      expect(result.notFound, isTrue);
      expect(await journal.loadCheckpoints(_notebook), hasLength(1));
    });

    test('commitFailed waits, counted across relaunches, then drops', () async {
      server.failCommits = true;

      for (var run = 1; run < HeadlessTurnFinisher.maxAttempts; run++) {
        final result = await build().finishNotebook(_notebook);
        expect(result.deferredTurnId, 'turn-1');
        final kept = (await journal.loadCheckpoints(_notebook)).single;
        expect(kept.commitAttempts, run);
      }

      final last = await build().finishNotebook(_notebook);

      expect(last.rejectedTurnIds, ['turn-1']);
      expect(server.commitCalls, HeadlessTurnFinisher.maxAttempts + 1,
          reason: 'one last try without the graph, refused too');
      expect(await journal.loadCheckpoints(_notebook), isEmpty);
      expect(server.applied, isEmpty);
    });

    test('at the commitFailed bound the words still commit without the graph',
        () async {
      // Refused while it carries the graph; the words alone go through.
      server.beforeCommit = () => server.failCommits =
          server.commitCalls <= HeadlessTurnFinisher.maxAttempts;

      for (var run = 1; run < HeadlessTurnFinisher.maxAttempts; run++) {
        expect(
            (await build().finishNotebook(_notebook)).deferredTurnId, 'turn-1');
      }
      final last = await build().finishNotebook(_notebook);

      expect(last.committedTurnIds, ['turn-1']);
      final entry = server.applied.single['entry'] as Map;
      expect(entry['text'], pending.transcript);
      expect(entry['entityIds'], isEmpty);
      expect(await journal.loadCheckpoints(_notebook), isEmpty);
    });
  });

  group('(b) an extraction checkpoint without a prepared commit', () {
    setUp(() async {
      await journal.persistTurn(_turn(
        stage: DurableStage.extracted,
        extraction: _acme.toJson(),
      ));
    });

    test('merges on the server snapshot, keeps the envelope, commits',
        () async {
      server.loseNextResponse = true;
      final first = await finisher.finishNotebook(_notebook);
      expect(first.deferredTurnId, 'turn-1');

      // The exact envelope was kept before it was sent.
      final kept = (await journal.loadCheckpoints(_notebook)).single;
      expect(kept.turn.stage, DurableStage.commitPending);
      expect(kept.turn.baseRevision, 3);
      expect(kept.preparedCommit, isNotNull);
      expect(kept.preparedCommit!.expectedRevision, 3);
      expect(kept.preparedCommit!.change.toJson(), server.applied.single);

      final second = await finisher.finishNotebook(_notebook);

      expect(second.committedTurnIds, ['turn-1']);
      expect(server.applied, hasLength(1), reason: 'one commit, replayed');
      expect(server.snapshotLoads, 1, reason: 'the retry did not re-merge');
      expect(extractor.calls, isEmpty);
      expect(await journal.loadCheckpoints(_notebook), isEmpty);
    });

    test('the merge uses the shared merge rules', () async {
      await finisher.finishNotebook(_notebook);

      final change = server.applied.single;
      final entity = (change['entities'] as List).single as Map;
      // MVP: a new entity's id is the slug of its name (readable memory).
      expect(entity['id'], 'acme');
      expect(entity['name'], 'Acme');
      expect((change['entry'] as Map)['entityIds'], [entity['id']]);
      expect(entity['mentions'], 1);
    });

    test('a snapshot not found keeps the turn and skips the notebook',
        () async {
      server.missing = true;

      final result = await finisher.finishNotebook(_notebook);
      await finisher.finishNotebook(_notebook);

      expect(result.notFound, isTrue);
      expect(server.snapshotLoads, 1, reason: 'once per notebook per run');
      expect(server.commitCalls, 0);
      expect(await journal.loadCheckpoints(_notebook), hasLength(1));
    });

    test('a stale revision on the checkpoint is not used', () async {
      await journal.persistTurn(_turn(
        stage: DurableStage.commitPending,
        extraction: _acme.toJson(),
        baseRevision: 1,
      ));

      final result = await finisher.finishNotebook(_notebook);

      expect(result.committedTurnIds, ['turn-1']);
      expect(server.commitCalls, 1, reason: 'merged at the snapshot revision');
    });
  });

  group('(c) no extraction yet', () {
    setUp(() async {
      await journal.persistTurn(_turn());
    });

    test('extracts once by turn id, then commits; twice is one commit',
        () async {
      server.loseNextResponse = true;
      final first = await finisher.finishNotebook(_notebook);
      expect(first.deferredTurnId, 'turn-1');
      expect(extractor.calls, hasLength(1));
      expect(extractor.calls.single.turnId, 'turn-1');
      expect(extractor.calls.single.notebookId, _notebook);

      final second = await finisher.finishNotebook(_notebook);

      expect(second.committedTurnIds, ['turn-1']);
      expect(extractor.calls, hasLength(1), reason: 'the result was kept');
      expect(server.applied, hasLength(1));
      expect(await journal.loadCheckpoints(_notebook), isEmpty);
    });

    test('the extraction result is checkpointed before the commit', () async {
      // The commit cannot leave the phone this time.
      server.beforeCommit = () => throw const SocketException('offline');

      await finisher.finishNotebook(_notebook);

      final kept = (await journal.loadCheckpoints(_notebook)).single;
      expect(kept.turn.extraction, _acme.toJson());
      expect(kept.preparedCommit, isNotNull);
      expect(server.applied, isEmpty);
    });

    test('a failed extraction leaves the turn for later', () async {
      extractor.failWith = const SocketException('offline');

      final result = await finisher.finishNotebook(_notebook);

      expect(result.deferredTurnId, 'turn-1');
      expect(server.commitCalls, 0);
      final kept = (await journal.loadCheckpoints(_notebook)).single;
      expect(kept.turn.stage, DurableStage.finalRecorded);
      expect(kept.extractAttempts, 0, reason: 'no network is delay');
    });

    test('a reused turn id commits the words with an empty patch, once',
        () async {
      extractor.failWith = const GraphExtractionException(
        'rejected',
        statusCode: 409,
        code: 'requestIdReused',
      );
      server.loseNextResponse = true;

      final first = await finisher.finishNotebook(_notebook);
      expect(first.deferredTurnId, 'turn-1');
      final second = await build().finishNotebook(_notebook);

      expect(second.committedTurnIds, ['turn-1']);
      expect(extractor.calls, hasLength(1));
      expect(server.applied, hasLength(1), reason: 'same request id');
      final entry = server.applied.single['entry'] as Map;
      expect(entry['text'], 'I work at Acme with Maya.');
      expect(entry['entityIds'], isEmpty);
      expect(await journal.loadCheckpoints(_notebook), isEmpty);
    });

    for (final (status, code) in const [
      (503, 'providerUnavailable'),
      (429, null),
      (408, null),
      (409, 'inProgress'),
    ]) {
      test('an outage ($status ${code ?? ''}) is delay: never counted',
          () async {
        extractor.failWith = GraphExtractionException(
          'unavailable',
          statusCode: status,
          code: code,
        );

        for (var run = 0; run < HeadlessTurnFinisher.maxAttempts + 2; run++) {
          final result = await build().finishNotebook(_notebook);
          expect(result.deferredTurnId, 'turn-1');
        }

        final kept = (await journal.loadCheckpoints(_notebook)).single;
        expect(kept.extractAttempts, 0);
        expect(kept.turn.extraction, isNull,
            reason: 'the graph is not given up');
        expect(server.commitCalls, 0);
      });
    }

    test('a malformed answer is not counted either', () async {
      extractor.failWith = const FormatException('bad patch');

      await build().finishNotebook(_notebook);

      expect(
          (await journal.loadCheckpoints(_notebook)).single.extractAttempts, 0);
    });

    test('definite refusals wait, counted across relaunches, up to a bound',
        () async {
      extractor.failWith = const GraphExtractionException(
        'rejected',
        statusCode: 400,
        code: 'invalidRequest',
      );

      for (var run = 1; run < HeadlessTurnFinisher.maxAttempts; run++) {
        final result = await build().finishNotebook(_notebook);
        expect(result.deferredTurnId, 'turn-1');
        final kept = (await journal.loadCheckpoints(_notebook)).single;
        expect(kept.extractAttempts, run);
        expect(server.commitCalls, 0);
      }

      final last = await build().finishNotebook(_notebook);

      expect(last.committedTurnIds, ['turn-1']);
      expect(extractor.calls, hasLength(HeadlessTurnFinisher.maxAttempts));
      expect((server.applied.single['entry'] as Map)['entityIds'], isEmpty);
      expect(await journal.loadCheckpoints(_notebook), isEmpty);
    });

    test('what the extractor is sent goes through forget redaction', () async {
      await journal.persistTurn(_turn(
        turnId: 'turn-2',
        requestId: 'request-2',
        transcript: 'Maya moved to Lisbon.',
      ));
      final redacted = <String>[];
      var loads = 0;
      final statesIn = <JournalState>[];
      final statesOut = <JournalState>[];
      finisher = build(
        redaction: TurnRedaction(
          ensureLoaded: () async => loads += 1,
          redact: (text) {
            redacted.add(text);
            return text.replaceAll('Maya', 'someone');
          },
          redactState: (state) {
            statesIn.add(state);
            final out = state.copyWith(entries: const []);
            statesOut.add(out);
            return out;
          },
        ),
      );

      final result = await finisher.finishNotebook(_notebook);

      expect(result.committedTurnIds, ['turn-1', 'turn-2']);
      expect(loads, greaterThan(0));
      expect(extractor.calls.map((c) => c.text),
          ['I work at Acme with someone.', 'someone moved to Lisbon.']);
      // The earlier turn reaches the extractor redacted too.
      expect(extractor.calls.last.recentConversation,
          [(role: Speaker.user, text: 'I work at Acme with someone.')]);
      // The snapshot is redacted before the extractor sees it.
      expect(statesIn, hasLength(2));
      for (var i = 0; i < 2; i++) {
        expect(identical(extractor.calls[i].state, statesOut[i]), isTrue);
      }
      // The entries keep the words as said, as the open notebook does.
      expect(server.applied.map((c) => (c['entry'] as Map)['text']),
          ['I work at Acme with Maya.', 'Maya moved to Lisbon.']);
    });

    test("Lumen's own turn commits without a model call", () async {
      await journal.forgetNotebook(_notebook);
      await journal.persistTurn(_turn(speaker: Speaker.assistant));

      final result = await finisher.finishNotebook(_notebook);

      expect(result.committedTurnIds, ['turn-1']);
      expect(extractor.calls, isEmpty);
      expect((server.applied.single['entry'] as Map)['entityIds'], isEmpty);
    });
  });

  test('turns commit in journal order and stop at the first that cannot',
      () async {
    await journal.persistTurn(_turn(turnId: 't1', requestId: 'r1'));
    await journal.persistTurn(_turn(
      turnId: 't2',
      requestId: 'r2',
      transcript: 'Maya leads the Atlas project.',
    ));
    await journal.persistTurn(_turn(turnId: 't3', requestId: 'r3'));
    var calls = 0;
    finisher = HeadlessTurnFinisher(
      journal: journal,
      commit: server.commit,
      loadSnapshot: server.snapshot,
      extract: (request) async {
        calls += 1;
        if (request.turnId == 't2') throw const SocketException('offline');
        return _acme;
      },
      redaction: TurnRedaction.none,
    );

    final result = await finisher.finishNotebook(_notebook);

    expect(result.committedTurnIds, ['t1']);
    expect(result.deferredTurnId, 't2');
    expect(calls, 2, reason: 't3 waits behind t2');
    final kept = await journal.loadCheckpoints(_notebook);
    expect(kept.map((c) => c.turn.turnId), ['t2', 't3']);
  });

  test('an empty journal does nothing', () async {
    final result = await finisher.finishNotebook(_notebook);
    expect(result.done, isTrue);
    expect(result.committedTurnIds, isEmpty);
    expect(server.commitCalls, 0);
    expect(server.snapshotLoads, 0);
  });
}
