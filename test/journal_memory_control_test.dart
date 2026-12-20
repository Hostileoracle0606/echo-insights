// LM-29 through the real JournalNotifier: removing an entity hides it at
// once, Undo restores it within the window, the RPC fires only after the
// window (or as soon as the app goes to the background), and an edit applies
// locally before the server call. Only the services are fakes.
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/logic/turn_state.dart';
import 'package:lumen/models/entity.dart';
import 'package:lumen/models/journal_entry.dart';
import 'package:lumen/models/journal_state.dart';
import 'package:lumen/models/relation.dart';
import 'package:lumen/models/session_brief.dart';
import 'dart:io';

import 'package:lumen/logic/forget_redaction.dart';
import 'package:lumen/providers/forget_redactor_provider.dart';
import 'package:lumen/providers/key_manager_provider.dart' show sealedHasPendingProvider, sealedReleasePendingProvider;
import 'package:lumen/providers/journal_provider.dart';
import 'package:lumen/providers/opening_prep_provider.dart';
import 'package:lumen/providers/supabase_provider.dart';
import 'package:lumen/services/key_errors.dart';
import 'package:lumen/services/pseudonym_store.dart';
import 'package:lumen/services/unfinished_forgets.dart';
import 'package:lumen/services/sealed_forget_service.dart';
import 'support/no_sealed_rows.dart';
import 'package:lumen/services/memory_control_service.dart';
import 'package:lumen/services/notebook_commit_service.dart';
import 'package:lumen/services/session_brief_service.dart';
import 'package:lumen/services/transcript_store.dart';
import 'package:lumen/services/turn_journal_service.dart';

const _notebookId = '8e03b8f4-4f20-4df3-8398-d854adc32b14';
final _seen = DateTime.utc(2026, 10, 20);

Entity _entity(String id, String name, {String? description}) => Entity(
      id: id,
      name: name,
      type: EntityType.person,
      description: description,
      metadata: const {},
      mentions: 1,
      firstSeen: _seen,
      lastSeen: _seen,
    );

JournalState _serverState() => JournalState(
      entries: [
        JournalEntry(
          id: 'entry-1',
          text: 'Priya and Maya.',
          createdAt: _seen,
          entityIds: const ['priya', 'maya'],
          relationIds: const ['priya__friend_of__maya'],
        ),
      ],
      entities: {
        'priya': _entity('priya', 'Priya'),
        'maya': _entity('maya', 'Maya', description: 'A friend.'),
      },
      relations: {
        'priya__friend_of__maya': Relation(
          id: 'priya__friend_of__maya',
          source: 'priya',
          target: 'maya',
          label: 'friend_of',
          metadata: const {},
          createdAt: _seen,
        ),
      },
      followUps: const [],
    );

class _FakeCommits implements NotebookCommitService {
  int snapshots = 0;

  /// An old sealed notebook opened on a phone that has no key for it.
  bool noKey = false;

  @override
  Future<NotebookSnapshot?> getNotebookSnapshot(String notebookId) async {
    snapshots += 1;
    if (noKey) throw const KeysMissingException();
    return NotebookSnapshot(
      notebookId: notebookId,
      revision: 3,
      state: _serverState(),
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeCommitsThrowing extends _FakeCommits {
  @override
  Future<NotebookSnapshot?> getNotebookSnapshot(String notebookId) async =>
      throw Exception('offline');
}

class _FakeMemory implements MemoryControlService {
  final removed = <String>[];
  final edits = <(String, String)>[];
  bool fail = false;

  @override
  Future<int> removeEntity(String entityId) async {
    if (fail) throw Exception('offline');
    removed.add(entityId);
    return 1;
  }

  @override
  Future<ForgetPreview> forgetEntity(String entityId,
      {bool eraseTranscripts = false}) async {
    removed.add(entityId);
    return ForgetPreview.fromJson(const {
      'notebooks': 1,
      'relations': 0,
      'followUps': 0,
      'askedQuestions': 0,
      'cards': 0,
      'briefDeleted': true,
    });
  }

  @override
  Future<ForgetPreview> previewForget(String entityId) async =>
      ForgetPreview.fromJson(const {});

  @override
  Future<int> editDescription(String entityId, String text) async {
    if (fail) throw Exception('offline');
    edits.add((entityId, text));
    return 1;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeBriefs implements SessionBriefService {
  SessionOpeningState state = SessionOpeningState(
    returning: true,
    brief: SessionBrief(
      focus: const [],
      openingThread: 't',
      openingLine: 'How is Priya?',
      pcm: Uint8List(2),
      sampleRate: 24000,
      createdAt: DateTime.utc(2026, 10, 21),
      playedAt: null,
    ),
  );
  bool fail = false;

  @override
  Future<SessionOpeningState> load() async {
    if (fail) throw StateError('offline');
    return state;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeTurnJournal implements TurnJournalService {
  @override
  Future<List<TurnJournalCheckpoint>> loadCheckpoints(String notebookId) async =>
      const [];

  @override
  Future<List<String>> listNotebookIdsWithTurns() async => const [];

  @override
  Future<void> clearPreparedCommit(
          {required String notebookId, required String turnId}) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// An earlier conversation, so the notebook opens quietly (no live session).
class _FakeTranscripts implements TranscriptStore {
  @override
  Future<List<ConversationTurn>> load(String notebookId, {int limit = 500}) async =>
      const [
        ConversationTurn(
          turnId: 'saved-1',
          role: Speaker.user,
          text: 'I met Priya.',
          createdAt: '2026-10-20T12:00:00.000Z',
        ),
      ];

  @override
  Future<void> save(String notebookId, ConversationTurn turn) async {}
}

class _OneRowCodec implements RowCodec {
  @override
  Future<Map<String, dynamic>> openRow({
    required String notebookId,
    required String table,
    required String rowId,
    required String fieldSet,
    required List<int> envelope,
  }) async =>
      {'text': 'I saw Priya Sharma today.'};

  @override
  Future<({String keyId, List<int> envelope})> sealRow({
    required String notebookId,
    required String table,
    required String rowId,
    required String fieldSet,
    required Map<String, dynamic> payload,
  }) async =>
      (keyId: 'k', envelope: const [1, 2, 3]);
}

class _MemStore implements PseudonymStore {
  String? value;
  @override
  Future<String?> read() async => value;
  @override
  Future<void> write(String json) async => value = json;
  @override
  Future<void> delete() async => value = null;
}

class _Harness {
  _Harness(
      {SealedForgetService? sealed,
      Future<bool> Function(String, String)? pending,
      _MemStore? disk})
      : _sealed = sealed ?? noSealedRows(),
        disk = disk ?? _MemStore(),
        hasPending = pending ?? ((nb, req) async => false) {
    container = ProviderContainer(overrides: [
      notebookCommitServiceProvider.overrideWithValue(commits),
      memoryControlServiceProvider.overrideWithValue(memory),
      sealedForgetProvider.overrideWithValue(_sealed),
      unfinishedForgetsProvider.overrideWithValue(
          UnfinishedForgetStore(this.disk, userId: () => 'u1')),
      sealedHasPendingProvider.overrideWithValue(hasPending),
      sealedReleasePendingProvider.overrideWithValue((nb, req) async {}),
      turnJournalServiceProvider.overrideWithValue(_FakeTurnJournal()),
      transcriptStoreProvider.overrideWithValue(_FakeTranscripts()),
      openingPrepProvider.overrideWithValue(prep),
      forgetRedactorProvider.overrideWithValue(redactor),
    ]);
  }

  final SealedForgetService _sealed;

  /// What the Keychain holds: shared by two harnesses, it is an app restart.
  final _MemStore disk;
  UnfinishedForgetStore get unfinished =>
      UnfinishedForgetStore(disk, userId: () => 'u1');
  final Future<bool> Function(String, String) hasPending;
  final redactor = ForgetRedactor();
  final briefs = _FakeBriefs();
  late final OpeningPrep prep = OpeningPrep(briefs);

  final commits = _FakeCommits();
  final memory = _FakeMemory();
  late final ProviderContainer container;

  JournalNotifier get journal => container.read(journalProvider.notifier);
  JournalState get state => container.read(journalProvider);
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  void goToBackground() {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  }

  group('forgetting and the brief held on the device', () {
    test('a brief the server deleted is not kept', () async {
      final h = _Harness();
      await h.prep.refresh();
      expect(h.prep.current?.brief, isNotNull);
      h.briefs.state =
          const SessionOpeningState(returning: true, brief: null);

      await h.journal.forgetEntity('priya');
      expect(h.prep.current?.brief, isNull);
    });

    test('a failed rewrite of the sealed rows forgets nothing', () async {
      // One sealed row that names her; the server refuses the rewrite.
      final failing = SealedForgetService(
        readRows: (table, columns) async => table == 'conversation_turns'
            ? [
                {'notebook_id': _notebookId, 'turn_id': 't', 'payload': '\\x01'}
              ]
            : const [],
        rewrite: (rows) async => throw Exception('offline'),
        codec: _OneRowCodec(),
      );
      final h = _Harness(sealed: failing);
      h.journal.enterNotebook(_notebookId);
      await Future<void>.delayed(Duration.zero);

      await expectLater(
          h.journal.forgetEntity('priya-sharma', name: 'Priya Sharma'), throwsA(anything));
      expect(h.memory.removed, isEmpty,
          reason: 'the server forget must not run if the saved words cannot be rewritten');
    });

    test('the name is armed before the rewrite, the server forgets after the '
        'first pass, and a second pass catches what was saved meanwhile',
        () async {
      final order = <String>[];
      late _Harness h;
      var reads = 0;
      final service = SealedForgetService(
        readRows: (table, columns) async {
          if (table != 'conversation_turns') return const [];
          reads += 1;
          order.add('read$reads armed=${h.redactor.names('Priya Sharma')} '
              'serverForgotten=${h.memory.removed.isNotEmpty}');
          return [
            {'notebook_id': _notebookId, 'turn_id': 't$reads', 'payload': '\\x01'}
          ];
        },
        rewrite: (rows) async {
          order.add('rewrite');
          return {'rewritten': rows.length};
        },
        codec: _OneRowCodec(),
      );
      h = _Harness(sealed: service);
      h.journal.enterNotebook(_notebookId);
      await Future<void>.delayed(Duration.zero);

      await h.journal.forgetEntity('priya-sharma', name: 'Priya Sharma');
      expect(order, [
        'read1 armed=true serverForgotten=false',
        'rewrite',
        'read2 armed=true serverForgotten=true',
        'rewrite',
      ]);
    });

    test('a Forget that cannot finish (offline) says the name is blocked and '
        'can be tried again', () async {
      final service = SealedForgetService(
        readRows: (table, columns) async => table == 'conversation_turns'
            ? [
                {'notebook_id': _notebookId, 'turn_id': 't', 'payload': '\\x01'}
              ]
            : const [],
        rewrite: (rows) async => throw const SocketException('offline'),
        codec: _OneRowCodec(),
      );
      final h = _Harness(sealed: service);
      h.journal.enterNotebook(_notebookId);
      await Future<void>.delayed(Duration.zero);
      await expectLater(
          h.journal.forgetEntity('priya-sharma', name: 'Priya Sharma'),
          throwsA(isA<ForgetPendingException>()));
      expect(h.memory.removed, isEmpty);
      expect(h.redactor.names('Priya Sharma'), isTrue,
          reason: 'the name stays blocked on this phone');
      // Back online: the same call finishes.
      final online = _Harness(sealed: noSealedRows());
      online.journal.enterNotebook(_notebookId);
      await Future<void>.delayed(Duration.zero);
      await online.journal.forgetEntity('priya-sharma', name: 'Priya Sharma');
      expect(online.memory.removed, ['priya-sharma']);
    });

    test('a Forget that could not finish is finished after an app restart, and '
        'only then is its marker cleared', () async {
      final disk = _MemStore();
      final failing = SealedForgetService(
        readRows: (table, columns) async => table == 'conversation_turns'
            ? [
                {'notebook_id': _notebookId, 'turn_id': 't', 'payload': '\\x01'}
              ]
            : const [],
        rewrite: (rows) async => throw const SocketException('offline'),
        codec: _OneRowCodec(),
      );
      // App run 1: offline.
      final first = _Harness(sealed: failing, disk: disk);
      first.journal.enterNotebook(_notebookId);
      await Future<void>.delayed(Duration.zero);
      await expectLater(
          first.journal.forgetEntity('priya-sharma', name: 'Priya Sharma'),
          throwsA(isA<ForgetPendingException>()));
      expect(first.memory.removed, isEmpty);
      final marker = (await first.unfinished.list()).single;
      expect(marker.entityId, 'priya-sharma');
      expect(marker.names, contains('Priya Sharma'));
      expect(await first.journal.resumeUnfinishedForgets(), 0,
          reason: 'still offline: nothing finishes, the marker stays');
      expect(await first.unfinished.list(), hasLength(1));

      // App run 2 (a restart: new notifier, same Keychain), still offline.
      final second = _Harness(sealed: failing, disk: disk);
      expect(await second.journal.resumeUnfinishedForgets(), 0);
      expect(await second.unfinished.list(), hasLength(1));

      // App run 3: back online. The sealed rewrite and the server forget run
      // by themselves, from the marker alone, and the marker is cleared.
      final third = _Harness(disk: disk);
      expect(await third.journal.resumeUnfinishedForgets(), 1);
      expect(third.memory.removed, ['priya-sharma']);
      expect(await third.unfinished.list(), isEmpty);
      expect(third.redactor.names('Priya Sharma'), isTrue,
          reason: 'the name is blocked again after a restart');
    });

    test('a Forget that finishes leaves no marker', () async {
      final h = _Harness();
      h.journal.enterNotebook(_notebookId);
      await Future<void>.delayed(Duration.zero);
      await h.journal.forgetEntity('priya-sharma', name: 'Priya Sharma');
      expect(await h.unfinished.list(), isEmpty);
    });

    test('a commit that already has sealed bytes waiting is not held back: it is '
        'the retry the Forget waits for', () {
      expect(shouldHoldCommit(holding: true, hasPendingSealed: false), isTrue);
      expect(shouldHoldCommit(holding: true, hasPendingSealed: true), isFalse);
      expect(shouldHoldCommit(holding: false, hasPendingSealed: false), isFalse);
    });

    test('the preview counts what the forget acts on: the same names', () async {
      final service = SealedForgetService(
        readRows: (table, columns) async => table == 'conversation_turns'
            ? [
                {'notebook_id': _notebookId, 'turn_id': 'a', 'payload': '\\x01'},
                {'notebook_id': _notebookId, 'turn_id': 'b', 'payload': '\\x01'},
              ]
            : const [],
        rewrite: (rows) async => {'rewritten': rows.length},
        codec: _OneRowCodec(),
      );
      final h = _Harness(sealed: service);
      h.journal.enterNotebook(_notebookId);
      await Future<void>.delayed(Duration.zero);
      final preview = await h.journal.previewForget('priya-sharma', name: 'Priya Sharma');
      expect(preview.transcriptPassages, 2);
    });

    test('if the reload fails the copy goes anyway', () async {
      final h = _Harness();
      await h.prep.refresh();
      h.briefs.fail = true;

      await h.journal.forgetEntity('priya');
      expect(h.prep.current?.brief, isNull);
    });
  });

  test('a notebook that needs a key this phone does not have asks for the '
      'phrase instead of saying "check your connection"', () async {
    final h = _Harness();
    h.commits.noKey = true;
    final result = await h.journal.enterNotebook(_notebookId);
    expect(result.succeeded, isFalse);
    expect(result.needsKeys, isTrue);
    expect(result.message, isNot(contains('connection')));

    // After the phrase restores this phone, the same notebook opens.
    h.commits.noKey = false;
    expect((await h.journal.enterNotebook(_notebookId)).succeeded, isTrue);
  });

  test('a network failure still says check your connection', () async {
    final h = _Harness();
    h.commits.snapshots = 0;
    // (A generic failure is not a missing key.)
    final failing = _FakeCommitsThrowing();
    final h2 = ProviderContainer(overrides: [
      notebookCommitServiceProvider.overrideWithValue(failing),
      memoryControlServiceProvider.overrideWithValue(_FakeMemory()),
      sealedForgetProvider.overrideWithValue(noSealedRows()),
      sealedHasPendingProvider.overrideWithValue((nb, req) async => false),
      sealedReleasePendingProvider.overrideWithValue((nb, req) async {}),
      turnJournalServiceProvider.overrideWithValue(_FakeTurnJournal()),
      transcriptStoreProvider.overrideWithValue(_FakeTranscripts()),
      openingPrepProvider.overrideWithValue(h.prep),
    ]);
    addTearDown(h2.dispose);
    final result =
        await h2.read(journalProvider.notifier).enterNotebook(_notebookId);
    expect(result.needsKeys, isFalse);
    expect(result.message, contains('connection'));
  });

  test('remove hides the entity at once and sends after the undo window', () {
    fakeAsync((async) {
      final h = _Harness();
      h.journal.enterNotebook(_notebookId);
      async.flushMicrotasks();

      RemovalOutcome? outcome;
      h.journal.removeEntity('priya').then((value) => outcome = value);
      async.flushMicrotasks();

      expect(h.state.entities.keys, ['maya']);
      expect(h.state.relations, isEmpty);
      expect(h.state.entries.single.entityIds, ['maya']);
      expect(h.state.entries.single.relationIds, isEmpty);
      expect(h.journal.suppressedEntityIds, contains('priya'));

      async.elapse(const Duration(seconds: 4));
      expect(h.memory.removed, isEmpty, reason: 'still inside the undo window');

      async.elapse(const Duration(seconds: 2));
      expect(h.memory.removed, ['priya']);
      expect(outcome, RemovalOutcome.removed);
      h.container.dispose();
    });
  });

  test('undo inside the window restores the entity and never sends', () {
    fakeAsync((async) {
      final h = _Harness();
      h.journal.enterNotebook(_notebookId);
      async.flushMicrotasks();

      RemovalOutcome? outcome;
      h.journal.removeEntity('priya').then((value) => outcome = value);
      async.elapse(const Duration(seconds: 2));

      expect(h.journal.undoRemove('priya'), isTrue);
      async.flushMicrotasks();

      expect(h.state.entities.keys, containsAll(['priya', 'maya']));
      expect(h.state.relations.keys, ['priya__friend_of__maya']);
      expect(h.state.entries.single.entityIds, ['priya', 'maya']);
      expect(h.state.entries.single.relationIds, ['priya__friend_of__maya']);
      expect(h.journal.suppressedEntityIds, isNot(contains('priya')));
      expect(outcome, RemovalOutcome.undone);

      async.elapse(const Duration(seconds: 10));
      expect(h.memory.removed, isEmpty);
      h.container.dispose();
    });
  });

  test('undoing one of two pending removals keeps the other hidden', () {
    fakeAsync((async) {
      final h = _Harness();
      h.journal.enterNotebook(_notebookId);
      async.flushMicrotasks();

      h.journal.removeEntity('maya');
      h.journal.removeEntity('priya');
      expect(h.journal.undoRemove('maya'), isTrue);

      expect(h.state.entities.keys, ['maya']);
      expect(h.state.relations, isEmpty);
      expect(h.state.entries.single.entityIds, ['maya']);
      expect(h.state.entries.single.relationIds, isEmpty);

      async.elapse(const Duration(seconds: 6));
      expect(h.memory.removed, ['priya']);
      h.container.dispose();
    });
  });

  test('undo after the removal was sent does nothing', () {
    fakeAsync((async) {
      final h = _Harness();
      h.journal.enterNotebook(_notebookId);
      async.flushMicrotasks();

      h.journal.removeEntity('priya');
      async.elapse(const Duration(seconds: 6));

      expect(h.journal.undoRemove('priya'), isFalse);
      expect(h.state.entities.keys, ['maya']);
      h.container.dispose();
    });
  });

  test('going to the background sends a pending removal straight away', () {
    fakeAsync((async) {
      final h = _Harness();
      h.journal.enterNotebook(_notebookId);
      async.flushMicrotasks();

      h.journal.removeEntity('priya');
      async.elapse(const Duration(seconds: 1));
      goToBackground();
      async.flushMicrotasks();

      expect(h.memory.removed, ['priya']);
      async.elapse(const Duration(seconds: 10));
      expect(h.memory.removed, ['priya'], reason: 'sent exactly once');
      h.container.dispose();
    });
  });

  test('a snapshot reload during the window keeps the entity hidden', () {
    fakeAsync((async) {
      final h = _Harness();
      h.journal.enterNotebook(_notebookId);
      async.flushMicrotasks();

      h.journal.removeEntity('priya');
      // Editing another entity fails and reloads the server snapshot, which
      // still has Priya: the pending removal must survive it.
      h.memory.fail = true;
      h.journal.editEntityDescription('maya', 'x').catchError((_) {});
      async.flushMicrotasks();

      expect(h.commits.snapshots, 2);
      expect(h.state.entities.keys, ['maya']);
      h.container.dispose();
    });
  });

  test('a failed removal brings the entity back and says so', () {
    fakeAsync((async) {
      final h = _Harness();
      h.journal.enterNotebook(_notebookId);
      async.flushMicrotasks();

      RemovalOutcome? outcome;
      h.journal.removeEntity('priya').then((value) => outcome = value);
      h.memory.fail = true;
      async.elapse(const Duration(seconds: 6));

      expect(outcome, RemovalOutcome.failed);
      expect(h.state.entities.keys, containsAll(['priya', 'maya']));
      expect(h.journal.suppressedEntityIds, isNot(contains('priya')));
      h.container.dispose();
    });
  });

  test('edit applies locally, marks it user-written, then calls the RPC', () {
    fakeAsync((async) {
      final h = _Harness();
      h.journal.enterNotebook(_notebookId);
      async.flushMicrotasks();

      h.journal.editEntityDescription('maya', '  My closest friend.  ');
      final maya = h.state.entities['maya']!;
      expect(maya.description, 'My closest friend.');
      expect(maya.descriptionSource, 'user');

      async.flushMicrotasks();
      expect(h.memory.edits, [('maya', 'My closest friend.')]);
      expect(h.commits.snapshots, 1, reason: 'no reload when the edit lands');
      h.container.dispose();
    });
  });

  test('a failed edit reloads the snapshot', () {
    fakeAsync((async) {
      final h = _Harness();
      h.journal.enterNotebook(_notebookId);
      async.flushMicrotasks();

      h.memory.fail = true;
      Object? error;
      h.journal
          .editEntityDescription('maya', 'My closest friend.')
          .catchError((Object e) => error = e);
      async.flushMicrotasks();

      expect(error, isNotNull);
      expect(h.commits.snapshots, 2);
      expect(h.state.entities['maya']!.description, 'A friend.');
      expect(h.state.entities['maya']!.descriptionSource, 'extracted');
      h.container.dispose();
    });
  });
}
