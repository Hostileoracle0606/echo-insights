// Review round 7: a Forget that could not finish is guaranteed to finish later.
// The marker is durable (it survives an app restart), per account, and is
// cleared only when the Forget succeeds.
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/providers/words_pending_provider.dart';
import 'package:lumen/providers/journal_provider.dart'
    show turnJournalServiceProvider;
import 'package:lumen/providers/supabase_provider.dart'
    show unfinishedForgetsProvider;
import 'package:lumen/providers/voice_services_provider.dart'
    show accountLocalCleanupProvider, deletedAccountCleanupProvider;
import 'package:lumen/services/forget_drops.dart';
import 'package:lumen/services/pseudonym_store.dart';
import 'package:lumen/services/turn_journal_service.dart';
import 'package:lumen/services/unfinished_forgets.dart';

import 'support/memory_words_pending.dart';

class _Mem implements PseudonymStore {
  String? value;
  @override
  Future<String?> read() async => value;
  @override
  Future<void> write(String json) async => value = json;
  @override
  Future<void> delete() async => value = null;
}

class _Journal implements TurnJournalService {
  _Journal(this.onForgetAll);
  final void Function() onForgetAll;
  @override
  Future<void> forgetAll() async => onForgetAll();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late _Mem disk;
  String? user = 'u1';
  // An "app run" is a new store object over the same disk.
  UnfinishedForgetStore run() =>
      UnfinishedForgetStore(disk, userId: () => user);

  setUp(() {
    disk = _Mem();
    user = 'u1';
  });

  test('a marker written by one app run is read by the next', () async {
    await run().add(
        const UnfinishedForget(entityId: 'maya-chen', names: ['Maya Chen']));
    final after = await run().list();
    expect(after.single.entityId, 'maya-chen');
    expect(after.single.names, ['Maya Chen']);
  });

  test('adding the same person twice keeps one marker; remove clears it',
      () async {
    final store = run();
    await store.add(const UnfinishedForget(entityId: 'a', names: ['A B']));
    await store
        .add(const UnfinishedForget(entityId: 'a', names: ['A B', 'Ann B']));
    expect((await store.list()).single.names, ['A B', 'Ann B']);
    await store.remove('a');
    expect(await store.list(), isEmpty);
  });

  test(
      'markers belong to the account: another account neither sees nor '
      'clears them', () async {
    await run().add(const UnfinishedForget(entityId: 'a', names: ['A B']));
    user = 'u2';
    expect(await run().list(), isEmpty);
    await run().remove('a');
    user = 'u1';
    expect(await run().list(), hasLength(1));
  });

  test('an unreadable disk is an error, not "nothing to finish"', () async {
    disk.value = '{not json';
    await expectLater(run().list(), throwsA(anything));
  });

  test('clearAll removes the whole item', () async {
    await run().add(const UnfinishedForget(entityId: 'a', names: ['A B']));
    await run().clearAll();
    expect(disk.value, isNull);
    expect(await run().list(), isEmpty);
  });

  test('account deletion clears the unfinished forgets with the local state',
      () async {
    await run().add(const UnfinishedForget(entityId: 'a', names: ['A B']));
    var journalCleared = false;
    final words = MemoryWordsPending()..ids.add('u1');
    final container = ProviderContainer(overrides: [
      accountLocalCleanupProvider.overrideWithValue(() async {}),
      turnJournalServiceProvider
          .overrideWithValue(_Journal(() => journalCleared = true)),
      unfinishedForgetsProvider.overrideWithValue(run()),
      wordsPendingStoreProvider.overrideWithValue(words),
    ]);
    addTearDown(container.dispose);
    await container.read(deletedAccountCleanupProvider)();
    expect(journalCleared, isTrue);
    expect(words.ids, isEmpty);
    expect(disk.value, isNull, reason: 'the names are gone with the account');
  });

  group('runUnfinishedForgets', () {
    test(
        'offline: the marker stays, across restarts, until a run succeeds; '
        'then it is cleared', () async {
      await run().add(
          const UnfinishedForget(entityId: 'maya-chen', names: ['Maya Chen']));
      var online = false;
      final seen = <String>[];
      Future<void> finish(UnfinishedForget f) async {
        seen.add(f.entityId);
        if (!online) throw const ForgetPendingException();
      }

      // App start 1 (offline), app start 2 (offline): still there.
      expect(await runUnfinishedForgets(run(), finish), 0);
      expect(await runUnfinishedForgets(run(), finish), 0);
      expect(await run().list(), hasLength(1));

      // App start 3, back online: finished and cleared.
      online = true;
      expect(await runUnfinishedForgets(run(), finish), 1);
      expect(await run().list(), isEmpty);
      expect(seen, ['maya-chen', 'maya-chen', 'maya-chen']);
      // Nothing left to do next time.
      expect(await runUnfinishedForgets(run(), finish), 0);
      expect(seen, hasLength(3));
    });

    test(
        'one that cannot finish does not stop the next, and an unexpected '
        'error keeps the marker too', () async {
      final store = run();
      await store.add(const UnfinishedForget(entityId: 'a', names: ['A B']));
      await store.add(const UnfinishedForget(entityId: 'b', names: ['B C']));
      final done = await runUnfinishedForgets(store, (f) async {
        if (f.entityId == 'a') throw StateError('boom');
      });
      expect(done, 1);
      expect((await store.list()).map((f) => f.entityId), ['a']);
    });

    test('two runs at once do the work once', () async {
      await run().add(const UnfinishedForget(entityId: 'a', names: ['A B']));
      var calls = 0;
      Future<void> finish(UnfinishedForget f) async {
        calls += 1;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      final store = run();
      final both = await Future.wait([
        runUnfinishedForgets(store, finish),
        runUnfinishedForgets(store, finish),
      ]);
      expect(calls, 1);
      expect(both, [1, 1], reason: 'both callers get the one run\'s answer');
    });
  });
}
