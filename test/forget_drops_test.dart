// Review round 4 (2, 3): what a Forget does with commits that are prepared or
// waiting for an answer and name the person, in the open notebook and in the
// others.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/logic/forget_redaction.dart';
import 'package:lumen/logic/turn_state.dart';
import 'package:lumen/logic/prepared_naming.dart';
import 'package:lumen/services/forget_drops.dart';
import 'package:lumen/services/notebook_commit_service.dart';
import 'package:lumen/services/turn_journal_service.dart';

FinalizedTurn _turn(String id, String nb, String transcript) => FinalizedTurn(
      turnId: id,
      sessionId: 's',
      notebookId: nb,
      speaker: Speaker.user,
      transcript: transcript,
      transcriptVersion: 1,
      transcriptHash: 'hash-$id',
      extractorVersion: 'extractor-1',
      generation: 1,
      commitRequestId: 'req-$id',
      stage: DurableStage.finalRecorded,
      finalizedAt: '2026-12-18T09:00:00.000Z',
    );

PreparedTurnCommit _prepared(String text, {List<String> entityIds = const []}) =>
    PreparedTurnCommit(
      expectedRevision: 1,
      change: ApplyTurnChange(
        entryText: text,
        entryEntityIds: entityIds,
        entryRelationIds: const [],
        entities: const [],
        relations: const [],
      ),
      entryId: 'e',
    );

void main() {
  late Directory dir;
  late TurnJournalService journal;
  final forgotten = ForgetRedactor()
    ..add('maya-chen', ['Maya Chen'])
    ..add('will', ['Will']);

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('lumen-drops-');
    journal = TurnJournalService(directoryProvider: () async => dir);
  });
  tearDown(() => dir.delete(recursive: true));

  group('reconcilePreparedForForget: which commits', () {
    test('drops one that names her, keeps the rest', () async {
      final a = _turn('a', 'nb', 'I met Maya Chen.');
      final b = _turn('b', 'nb', 'Nothing here.');
      final c = _turn('c', 'nb', 'I met Maya Chen again.');
      final prepared = {
        'a': _prepared('I met Maya Chen.'),
        'b': _prepared('Nothing here.'),
        'c': _prepared('I met Maya Chen again.'),
      };
      for (final t in [a, b, c]) {
        await journal.persistTurn(t);
        await journal.persistPreparedCommit(turn: t, preparedCommit: prepared[t.turnId]!);
      }
      await reconcilePreparedForForget(
        prepared: prepared,
        pendingTurns: [a, b, c],
        forgotten: forgotten,
        // c was already sent once: its bytes wait for an answer.
        hasPending: (nb, req) async => req == 'req-c',
        journal: journal,
        reloadSnapshot: () async => true,
      );
      expect(prepared.keys, ['b', 'c']);
      final saved = {
        for (final cp in await journal.loadCheckpoints('nb')) cp.turn.turnId: cp.preparedCommit
      };
      expect(saved['a'], isNull, reason: 'its journal copy is gone');
      expect(saved['b'], isNotNull);
      expect(saved['c'], isNotNull);
    });

    test('a one-word forgotten name does not make a commit drop (R34)', () async {
      final a = _turn('a', 'nb', 'I will see Will.');
      final prepared = {'a': _prepared('I will see Will.', entityIds: ['will'])};
      await journal.persistTurn(a);
      var reloads = 0;
      await reconcilePreparedForForget(
        prepared: prepared,
        pendingTurns: [a],
        forgotten: forgotten,
        hasPending: (nb, req) async => false,
        journal: journal,
        reloadSnapshot: () async {
          reloads += 1;
          return true;
        },
      );
      expect(reloads, 0);
      expect(prepared.keys, ['a']);
    });
  });

  group('clearOtherNotebookPending', () {
    test('releases the sealed bytes of another notebook\'s turn that names her, '
        'and its prepared commit; leaves the rest', () async {
      final named = _turn('n', 'other', 'I met Maya Chen.');
      final clean = _turn('c', 'other', 'Weather.');
      final unsent = _turn('u', 'other', 'I met Maya Chen too.');
      final open = _turn('o', 'open', 'I met Maya Chen.');
      for (final t in [named, clean, unsent, open]) {
        await journal.persistTurn(t);
        await journal.persistPreparedCommit(turn: t, preparedCommit: _prepared(t.transcript));
      }
      final released = <String>[];
      final cleared = await clearOtherNotebookPending(
        journal: journal,
        activeNotebookId: 'open',
        forgotten: forgotten,
        // n, c and o have bytes waiting; u does not.
        hasPending: (nb, req) async => {'req-n', 'req-c', 'req-o'}.contains(req),
        release: (nb, req) async => released.add('$nb/$req'),
      );
      expect(cleared, 1);
      expect(released, ['other/req-n'],
          reason: 'not the clean one, not the unsent one, not the open notebook');
      final other = {
        for (final cp in await journal.loadCheckpoints('other')) cp.turn.turnId: cp.preparedCommit
      };
      expect(other['n'], isNull);
      expect(other['c'], isNotNull);
      expect(other['u'], isNotNull);
      expect((await journal.loadCheckpoints('open')).single.preparedCommit, isNotNull);
    });
  });

  group('reconcilePreparedForForget (order and the offline case)', () {
    test('the snapshot is reloaded BEFORE the prepared commit is dropped, so a '
        'held turn re-prepares on the reloaded state', () async {
      final a = _turn('a', 'nb', 'I met Maya Chen.');
      final prepared = {'a': _prepared('I met Maya Chen.')};
      await journal.persistTurn(a);
      await journal.persistPreparedCommit(turn: a, preparedCommit: prepared['a']!);
      final events = <String>[];
      await reconcilePreparedForForget(
        prepared: prepared,
        pendingTurns: [a],
        forgotten: forgotten,
        hasPending: (nb, req) async => false,
        journal: journal,
        reloadSnapshot: () async {
          // While the reload runs the old prepared commit is still there (the
          // optimistic merge is not yet rolled back, nothing re-prepares).
          events.add('reload sees prepared=${prepared.containsKey('a')}');
          return true;
        },
      );
      expect(events, ['reload sees prepared=true']);
      expect(prepared, isEmpty, reason: 'dropped once the state is rolled back');
      expect((await journal.loadCheckpoints('nb')).single.preparedCommit, isNull);
    });

    test('offline: the reload fails, nothing is stranded and nothing is sent '
        'naming her: the prepared commit is kept, redacted in place, and the '
        'Forget is told it could not finish', () async {
      final a = _turn('a', 'nb', 'I met Maya Chen.');
      final prepared = <String, PreparedTurnCommit>{
        'a': const PreparedTurnCommit(
          expectedRevision: 1,
          change: ApplyTurnChange(
            entryText: 'I met Maya Chen.',
            entryEntityIds: ['maya-chen', 'lisbon'],
            entryRelationIds: ['maya-chen__lives_in__lisbon'],
            entities: [],
            relations: [],
            followUp: FollowUpContent(
                question: 'How is Maya Chen?',
                reason: '',
                targetEntityIds: ['maya-chen']),
          ),
          entryId: 'e',
        ),
      };
      await journal.persistTurn(a);
      await journal.persistPreparedCommit(turn: a, preparedCommit: prepared['a']!);

      await expectLater(
          reconcilePreparedForForget(
            prepared: prepared,
            pendingTurns: [a],
            forgotten: forgotten,
            hasPending: (nb, req) async => false,
            journal: journal,
            reloadSnapshot: () async => false,
          ),
          throwsA(isA<ForgetPendingException>()));

      expect(prepared.keys, ['a'], reason: 'kept: the held turn still has what to send');
      final kept = prepared['a']!.change;
      expect(kept.entryText, 'I met someone.');
      expect(kept.entryEntityIds, ['lisbon']);
      expect(kept.entryRelationIds, isEmpty);
      expect(kept.followUp, isNull, reason: 'a follow-up about her is not sent');
      expect(preparedNamesForgotten(kept, forgotten), isFalse);
      // The same in the journal, so a restart does not bring the name back.
      final saved = (await journal.loadCheckpoints('nb')).single.preparedCommit!;
      expect(saved.change.entryText, 'I met someone.');
    });

    test('nothing names her: no reload, nothing changes', () async {
      final a = _turn('a', 'nb', 'Weather.');
      final prepared = {'a': _prepared('Weather.')};
      var reloads = 0;
      await reconcilePreparedForForget(
        prepared: prepared,
        pendingTurns: [a],
        forgotten: forgotten,
        hasPending: (nb, req) async => false,
        journal: journal,
        reloadSnapshot: () async {
          reloads += 1;
          return true;
        },
      );
      expect(reloads, 0);
      expect(prepared.keys, ['a']);
    });
  });
}
