// Cross-feature recall scenarios (forget, auto-forget, name swap) over the harness of
// journal_session_lifecycle_test.dart, copied because its fakes are private. Real
// JournalNotifier and GeminiLiveClient; the socket, mic, speaker and network are fakes.
// (original header: end to end through the real
// JournalNotifier and GeminiLiveClient: only the socket, the microphone, the
// speaker and the token source are fakes.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/audio/audio_output.dart';
import 'package:lumen/audio/pcm_capture.dart';
import 'package:lumen/audio/pcm_player.dart';
import 'package:lumen/logic/turn_state.dart' hide CommitCommitted;
import 'package:lumen/models/follow_up.dart';
import 'package:lumen/models/graph_patch.dart';
import 'package:lumen/models/journal_entry.dart';
import 'package:lumen/models/journal_state.dart';
import 'package:lumen/models/session_brief.dart';
import 'package:lumen/models/session_card.dart';
import 'package:lumen/providers/key_manager_provider.dart' show sealedHasPendingProvider, sealedReleasePendingProvider;
import 'package:lumen/providers/journal_provider.dart';
import 'package:lumen/providers/opening_prep_provider.dart';
import 'package:lumen/providers/supabase_provider.dart';
import 'support/no_sealed_rows.dart';
import 'package:lumen/providers/voice_services_provider.dart';
import 'package:lumen/services/extract_graph_service.dart';
import 'package:lumen/services/extraction_context.dart';
import 'package:lumen/services/gemini_live_client.dart';
import 'package:lumen/services/live_credentials.dart';
import 'package:lumen/services/memory_control_service.dart';
import 'package:lumen/logic/pseudonym/pseudonym_map.dart';
import 'package:lumen/logic/slugify.dart';
import 'package:lumen/logic/merge.dart' as merge_logic;
import 'package:lumen/models/entity.dart';
import 'package:lumen/services/notebook_commit_service.dart';
import 'package:lumen/services/notebook_runtime_service.dart';
import 'package:lumen/services/retrieve_memory_service.dart';
import 'package:lumen/services/session_brief_service.dart';
import 'package:lumen/services/session_card_service.dart';
import 'package:lumen/services/user_graph_service.dart';
import 'package:lumen/logic/cross_session_memory.dart';
import 'package:lumen/services/supabase_service.dart';
import 'package:lumen/services/transcript_store.dart';
import 'package:lumen/services/turn_journal_service.dart';

import 'package:lumen/logic/forget_redaction.dart';
import 'package:lumen/providers/forget_redactor_provider.dart';
import 'package:lumen/services/pseudonym_store.dart';
import 'package:lumen/services/unfinished_forgets.dart';

import 'support/fake_live_socket.dart';
import 'support/pseudonyms.dart' show MemoryStore;

const _notebookId = '8e03b8f4-4f20-4df3-8398-d854adc32b14';
const _otherNotebookId = '5c1d2a9e-7b3f-4e8a-9d61-0f2b7c4e8a13';

class _FakeMic implements MicCapture {
  void Function(Uint8List)? _onChunk;
  int starts = 0;
  int stops = 0;
  bool get recording => _onChunk != null;

  void speak(int n) => _onChunk?.call(Uint8List.fromList([n, n]));

  @override
  Future<bool> hasPermission() async => true;

  @override
  Future<void> start(void Function(Uint8List pcm16) onChunk) async {
    starts += 1;
    _onChunk = onChunk;
  }

  @override
  Future<void> stop() async {
    stops += 1;
    _onChunk = null;
  }
}

class _Backend implements PcmAudioBackend {
  @override
  Future<void> start() async {}
  @override
  Future<void> schedule(Uint8List pcm16, int sampleRate) async {}
  @override
  Future<void> stop() async {}
  @override
  Future<void> dispose() async {}
}

class _FakeCommits implements NotebookCommitService {
  _FakeCommits(this.state);
  JournalState state;
  bool failSnapshots = false;
  int commits = 0;
  int snapshotReads = 0;

  /// What the server says it dropped from the next commit.
  List<String> suppressNext = const [];

  @override
  Future<NotebookSnapshot?> getNotebookSnapshot(String notebookId) async {
    if (failSnapshots) throw StateError('offline');
    snapshotReads += 1;
    return NotebookSnapshot(notebookId: notebookId, revision: 3, state: state);
  }

  // Commits succeed, so the durable queue keeps moving past each turn.
  @override
  Future<CommitOutcome> commitNotebook({
    required String notebookId,
    required int expectedRevision,
    required String requestId,
    required NotebookChange change,
  }) async {
    commits += 1;
    final suppressed = suppressNext;
    suppressNext = const [];
    return CommitCommitted(
      requestId: requestId,
      revision: expectedRevision + 1,
      suppressedIds: suppressed,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeTurnJournal implements TurnJournalService {
  @override
  Future<List<String>> listNotebookIdsWithTurns() async => const [];

  @override
  Future<void> clearPreparedCommit(
          {required String notebookId, required String turnId}) async {}

  @override
  Future<void> persistTurn(FinalizedTurn turn) async {}

  @override
  Future<void> persistPreparedCommit({
    required FinalizedTurn turn,
    required PreparedTurnCommit preparedCommit,
  }) async {}

  @override
  Future<void> forgetTurn(
      {required String notebookId, required String turnId}) async {}

  @override
  Future<List<TurnJournalCheckpoint>> loadCheckpoints(
          String notebookId) async =>
      const [];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Records what reaches the extraction model.
class _FakeExtractor implements ExtractGraphService {
  final texts = <String>[];
  final recent = <String>[];
  final states = <JournalState>[];

  /// The patch the next call returns (then empty again).
  GraphPatch? next;

  @override
  Future<GraphPatch> extract({
    required String notebookId,
    required String turnId,
    required String extractorVersion,
    required String text,
    required JournalState state,
    required String mode,
    List<({Speaker role, String text})> recentConversation = const [],
    List<String> retrievedEntityIds = const [],
    FollowUp? answeringFollowUp,
    int tokenBudget = defaultExtractionTokenBudget,
    int maxRetries = 2,
    DateTime? spokenAt,
    Set<String> earlierSessionIds = const {},
  }) async {
    texts.add(text);
    states.add(state);
    recent.addAll(recentConversation.map((t) => t.text));
    final patch = next ?? GraphPatch.empty();
    next = null;
    return patch;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _NoMemory implements RetrieveMemoryService {
  final queries = <String>[];
  final states = <JournalState?>[];

  @override
  Future<MemoryRetrieval> retrieveResult({
    required String query,
    required String notebookId,
    String? question,
    JournalState? state,
    RetrievalScope scope = RetrievalScope.notebook,
    Duration? timeout,
  }) async {
    queries.add(query);
    states.add(state);
    return MemoryRetrieval.empty;
  }

  @override
  Future<String> retrieve({
    required String query,
    required String notebookId,
    required JournalState state,
  }) async =>
      '';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeTranscripts implements TranscriptStore {
  _FakeTranscripts(this.turns);
  List<ConversationTurn> turns;
  final saved = <ConversationTurn>[];

  @override
  Future<List<ConversationTurn>> load(String notebookId,
          {int limit = 500}) async =>
      turns;

  @override
  Future<void> save(String notebookId, ConversationTurn turn) async =>
      saved.add(turn);
}

class _NoNotebookInserts implements SupabaseService {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      fail('unexpected Supabase call: ${invocation.memberName}');
}

/// Records close-session requests; [onClose] decides how each one ends.
class _FakeCards implements SessionCardService {
  final closed = <String>[];
  final drafted = <String>[];
  Future<SessionCard?> Function(String notebookId)? onClose;

  @override
  Future<SessionCard?> close(String notebookId, {int maxRetries = 2}) {
    closed.add(notebookId);
    return onClose?.call(notebookId) ?? Future.value(null);
  }

  @override
  Future<SessionCard?> draft(String notebookId) {
    drafted.add(notebookId);
    return Future.value(null);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The session-brief backend: [state] is what the sign-in load returns
/// (null: the load fails), and every write is recorded.
class _FakeBriefs implements SessionBriefService {
  SessionOpeningState? state;
  int loads = 0;
  final requested = <String>[];
  final played = <DateTime>[];
  Future<void> Function(String notebookId)? onRequest;

  @override
  Future<SessionOpeningState> load() async {
    loads += 1;
    final loaded = state;
    if (loaded == null) throw StateError('no brief state');
    return loaded;
  }

  @override
  Future<void> requestBrief(String notebookId) {
    requested.add(notebookId);
    return onRequest?.call(notebookId) ?? Future.value();
  }

  @override
  Future<void> markPlayed(DateTime createdAt) async => played.add(createdAt);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// get_user_graph: the user's memory from earlier sessions, or a failure.
class _FakeUserGraph implements UserGraphService {
  EarlierMemory? graph;
  bool fails = false;
  int loads = 0;

  @override
  Future<EarlierMemory?> load() async {
    loads += 1;
    return fails ? null : graph;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeMemory implements MemoryControlService {
  final forgotten = <String>[];
  final erased = <bool>[];
  bool fails = false;
  @override
  Future<ForgetPreview> forgetEntity(String entityId,
      {bool eraseTranscripts = false}) async {
    if (fails) throw StateError('offline');
    forgotten.add(entityId);
    erased.add(eraseTranscripts);
    return const ForgetPreview(
        notebooks: 2, relations: 1, followUps: 1, askedQuestions: 1, cards: 2, briefDeleted: true);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Harness {
  _Harness({
    JournalState? state,
    List<ConversationTurn> history = const [],
    Duration openingTimeout = const Duration(seconds: 10),
    SupabaseService? supabase,
    PseudonymStore? forgottenStore,
  })  : transcripts = _FakeTranscripts(history),
        commits = _FakeCommits(state ?? JournalState.empty()),
        forgotten = ForgetRedactor(
            store: forgottenStore ?? MemoryStore(), ownerId: () => 'user-1') {
    credentials = LiveCredentials(fetch: () async {
      tokensMinted += 1;
      final now = DateTime.now();
      return LiveSessionReady(
        sessionToken: 'auth_tokens/t$tokensMinted',
        expiresAt: now.add(const Duration(minutes: 30)),
        newSessionExpiresAt: now.add(const Duration(minutes: 10)),
        model: 'gemini-3.1-flash-live-preview',
      );
    });
    container = ProviderContainer(overrides: [
      notebookCommitServiceProvider.overrideWithValue(commits),
      extractGraphServiceProvider.overrideWithValue(extractor),
      retrieveMemoryServiceProvider.overrideWithValue(retrievals),
      userGraphServiceProvider.overrideWithValue(userGraph),
      earlierMemoryCacheProvider.overrideWithValue(EarlierMemoryCache(
          () => userGraph.load(),
          retryAfter: Duration.zero)),
      turnJournalServiceProvider.overrideWithValue(_FakeTurnJournal()),
      transcriptStoreProvider.overrideWithValue(transcripts),
      openingTimeoutProvider.overrideWithValue(openingTimeout),
      supabaseServiceProvider
          .overrideWithValue(supabase ?? _NoNotebookInserts()),
      sessionCardServiceProvider.overrideWithValue(cards),
      sessionBriefServiceProvider.overrideWithValue(briefs),
      memoryControlServiceProvider.overrideWithValue(memory),
      sealedForgetProvider.overrideWithValue(noSealedRows()),
      sealedHasPendingProvider.overrideWithValue((nb, req) async => false),
      sealedReleasePendingProvider.overrideWithValue((nb, req) async {}),
      forgetRedactorProvider.overrideWithValue(forgotten),
      unfinishedForgetsProvider.overrideWithValue(unfinished),
      liveCredentialsProvider.overrideWithValue(credentials),
      audioOutputProvider.overrideWithValue(
        AudioOutput(createPlayer: () => PcmPlayer(backend: _Backend())),
      ),
      micCaptureFactoryProvider.overrideWithValue(() => mic),
      liveClientFactoryProvider.overrideWithValue(
        ({required String sessionToken, required String model}) =>
            GeminiLiveClient(
          sessionToken: sessionToken,
          model: model,
          systemInstruction: 'system',
          voice: 'Aoede',
          tools: const [],
          channelFactory: (uri) {
            final socket = FakeLiveSocket(uri);
            sockets.add(socket);
            return socket;
          },
        ),
      ),
    ]);
    credentials.start();
  }

  final _FakeTranscripts transcripts;
  final _FakeCommits commits;
  final ForgetRedactor forgotten;
  final extractor = _FakeExtractor();
  final retrievals = _NoMemory();
  final userGraph = _FakeUserGraph();
  final cards = _FakeCards();
  final briefs = _FakeBriefs();
  final memory = _FakeMemory();
  final unfinished =
      UnfinishedForgetStore(MemoryStore(), userId: () => 'user-1');
  late final ProviderContainer container;
  late final LiveCredentials credentials;
  final mic = _FakeMic();
  final sockets = <FakeLiveSocket>[];
  int tokensMinted = 0;

  JournalNotifier get journal => container.read(journalProvider.notifier);
  OpeningPrep get prep => container.read(openingPrepProvider);
  FakeLiveSocket get socket => sockets.last;

  Future<void> waitForSocket(int count) async {
    for (var i = 0; i < 200 && sockets.length < count; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(sockets, hasLength(count));
  }

  /// Taps the mic in the open notebook and plays the server's setup ack.
  Future<NotebookTransitionResult> startLive(
      {void Function()? beforeSetup}) async {
    final starting = journal.startSession();
    await waitForSocket(sockets.length + 1);
    beforeSetup?.call();
    socket.serverSends({'setupComplete': <String, dynamic>{}});
    return starting;
  }

  void dispose() {
    credentials.stop();
    container.dispose();
  }
}

/// The texts of the one context message sent before Lumen's first reply.
List<Object?> _contextTexts(FakeLiveSocket socket) {
  final context = socket.sent
      .map((m) => m['client_content'])
      .whereType<Map<String, dynamic>>()
      .single;
  expect(context['turn_complete'], isFalse);
  return [
    for (final turn in context['turns'] as List)
      (((turn as Map)['parts'] as List).single as Map)['text'],
  ];
}

/// The words of a bundled clip, as the app reads them.
String _bundledText(String name) =>
    File('assets/audio/$name.txt').readAsStringSync().trim();

JournalEntry _entry(String text) => JournalEntry(
      id: 'entry-1',
      text: text,
      createdAt: DateTime.utc(2026, 9, 20, 12),
      entityIds: const [],
      relationIds: const [],
    );

final _t0 = DateTime.utc(2026, 11, 1);

Entity _ent(String id, String name, EntityType type,
        {String? description, List<String>? questions, int mentions = 1}) =>
    Entity(
      id: id,
      name: name,
      type: type,
      description: description,
      metadata: const {},
      mentions: mentions,
      firstSeen: _t0,
      lastSeen: _t0,
      questions: questions,
    );

JournalState _stateOf(List<Entity> entities, {List<JournalEntry> entries = const []}) =>
    JournalState.empty().copyWith(
      entities: {for (final e in entities) e.id: e},
      entries: entries,
    );

// Two days old, whenever the test runs: a brief older than the 21-day limit
// (sessionBriefMaxAge) is not played, so a fixed date made these scenarios
// fail once the calendar passed it.
final _briefDay = DateTime.now().toUtc().subtract(const Duration(days: 2));

SessionBrief _briefAbout(String line, List<String> focus, String thread) =>
    SessionBrief(
      focus: focus,
      openingThread: thread,
      openingLine: line,
      createdAt: _briefDay,
      playedAt: null,
      pcm: Uint8List(24000),
      sampleRate: 24000,
    );

final _priyaBrief = _briefAbout(
    'Hi again. How is Priya Raman\'s leg?',
    const ['Priya Raman', 'Halvorsen Group'],
    'Priya Raman\'s stress fracture');
final _halvorsenBrief = _briefAbout(
    'Hi. How is work at Halvorsen Group?', const ['work'], 'work at Halvorsen Group');

// Graph as the server holds it before the forget, and as it returns it after.
JournalState _beforeForget() => _stateOf([
      _ent('priya-raman', 'Priya Raman', EntityType.person,
          description: 'My sister. Stress fracture'),
      _ent('halvorsen-group', 'Halvorsen Group', EntityType.organization,
          description: 'Where I work'),
      _ent('city-marathon', 'City Marathon', EntityType.event,
          description: 'Priya Raman\'s first marathon',
          questions: ['How is Priya Raman\'s training going?']),
      _ent('priya-nair', 'Priya Nair', EntityType.person,
          description: 'Colleague at Halvorsen Group'),
    ], entries: [
      _entry('Priya Raman has a stress fracture. Priya Nair is at Halvorsen Group.')
    ]);

JournalState _afterForget({bool entriesRedacted = false}) => _stateOf([
      _ent('halvorsen-group', 'Halvorsen Group', EntityType.organization,
          description: 'Where I work'),
      _ent('city-marathon', 'City Marathon', EntityType.event,
          description: 'someone\'s first marathon',
          questions: ['How is someone\'s training going?']),
      _ent('priya-nair', 'Priya Nair', EntityType.person,
          description: 'Colleague at Halvorsen Group'),
    ], entries: [
      _entry(entriesRedacted
          ? 'someone has a stress fracture. Priya Nair is at Halvorsen Group.'
          : 'Priya Raman has a stress fracture. Priya Nair is at Halvorsen Group.')
    ]);

ConversationTurn _turn(String id, Speaker role, String text, {String? contextText}) =>
    ConversationTurn(
      turnId: id,
      role: role,
      text: text,
      createdAt: '2026-11-05T10:00:0${id.length % 10}Z',
      contextText: contextText,
    );

Future<void> _settle() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void _userSays(FakeLiveSocket socket, String text) => socket
  ..serverSends({
    'serverContent': {
      'inputTranscription': {'text': text, 'finished': true},
    },
  })
  ..serverSends({
    'serverContent': {'turnComplete': true},
  });

Future<String> _newSessionContext(_Harness h, {String id = _notebookId}) async {
  final entering = h.journal.enterNotebook(id);
  await h.waitForSocket(h.sockets.length + 1);
  h.socket.serverSends({'setupComplete': <String, dynamic>{}});
  expect((await entering).succeeded, isTrue);
  return _contextTexts(h.socket).first as String;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Harness h;
  tearDown(() => h.dispose());

  group('opening a new session', () {
    test('after auto-forget the brief and graph survive: the opening still carries them',
        () async {
      h = _Harness(); // S3's own snapshot is empty, as the server returns it
      h.briefs.state = SessionOpeningState(returning: true, brief: _priyaBrief);
      await h.prep.refresh();
      final context = await _newSessionContext(h);
      expect(context, contains('[opening said] "Hi again. How is Priya Raman\'s leg?"'));
      expect(context, contains('"focus":["Priya Raman","Halvorsen Group"]'));
      expect(context.split('\n').last, startsWith('[graph summary] '));
    });

    test('after forget the deleted brief is not spoken or sent; the fallback opens',
        () async {
      h = _Harness(state: _beforeForget());
      h.briefs.state = SessionOpeningState(returning: true, brief: _priyaBrief);
      await h.prep.refresh();
      await h.journal.enterNotebook(_otherNotebookId);
      // The server deleted the brief and redacted the graph.
      h.briefs.state = const SessionOpeningState(returning: true, brief: null);
      h.commits.state = _afterForget();
      await h.journal.forgetEntity('priya-raman');
      expect(h.memory.forgotten, ['priya-raman']);
      expect(h.prep.current!.brief, isNull);
      await h.journal.leaveNotebook();

      h.commits.state = JournalState.empty();
      final context = await _newSessionContext(h);
      expect(context.toLowerCase(), isNot(contains('raman')));
      expect(context, isNot(contains('[session brief]')));
      expect(context, startsWith('[opening said] "${_bundledText('lumen_returning')}"'));
      expect(
        h.journal.transcriptRows.map((r) => r.turn.text).join(' ').toLowerCase(),
        isNot(contains('raman')),
      );
    });

    test('if the brief cannot be reloaded after a forget, the held copy is dropped',
        () async {
      h = _Harness(state: _beforeForget());
      h.briefs.state = SessionOpeningState(returning: true, brief: _priyaBrief);
      await h.prep.refresh();
      await h.journal.enterNotebook(_otherNotebookId);
      h.briefs.state = null; // load() throws
      h.commits.state = _afterForget();
      await h.journal.forgetEntity('priya-raman');
      expect(h.prep.current!.brief, isNull);
      expect(h.prep.current!.returning, isTrue);
      await h.journal.leaveNotebook();

      h.commits.state = JournalState.empty();
      final context = await _newSessionContext(h);
      expect(context.toLowerCase(), isNot(contains('raman')));
    });

    test('after forget, a new brief about surviving memory opens the session',
        () async {
      h = _Harness();
      h.briefs.state = SessionOpeningState(returning: true, brief: _halvorsenBrief);
      await h.prep.refresh();
      final context = await _newSessionContext(h);
      expect(context, contains('[opening said] "Hi. How is work at Halvorsen Group?"'));
      expect(context, contains('"openingThread":"work at Halvorsen Group"'));
      expect(context.toLowerCase(), isNot(contains('raman')));
    });

    test('a reopened notebook\'s graph summary keeps surviving memory and drops her',
        () async {
      h = _Harness(state: _beforeForget());
      await h.journal.enterNotebook(_notebookId);
      h.commits.state = _afterForget();
      await h.journal.forgetEntity('priya-raman');
      await h.startLive();
      final summary = (_contextTexts(h.socket).first as String);
      expect(summary, startsWith('[graph summary] '));
      expect(summary, contains('Halvorsen Group'));
      expect(summary, contains('Priya Nair'));
      expect(summary, contains('How is someone\'s training going?'));
      expect(summary.toLowerCase(), isNot(contains('raman')));
    });

    test('forget with the snapshot reload failing still leaves her out of the summary',
        () async {
      h = _Harness(state: _beforeForget());
      await h.journal.enterNotebook(_notebookId);
      h.commits.failSnapshots = true; // the RPC worked, the reload did not
      await h.journal.forgetEntity('priya-raman');
      await h.startLive();
      final summary = (_contextTexts(h.socket).first as String);
      expect(summary.toLowerCase(), isNot(contains('raman')));
      expect(summary, contains('How is someone\'s training going?'),
          reason: 'redacted at the forget, as the server does (LM-63)');
      expect(summary, contains('Priya Nair'));
    });

    // The fake mirrors the server, which since LM-63 returns each entry's
    // context_text (see memory_recall_scenarios_test.sql, BUG-2).
    test('resume context after forget does not repeat her name', () async {
      h = _Harness(state: _afterForget(entriesRedacted: true));
      await h.journal.enterNotebook(_notebookId);
      await h.startLive();
      final texts = _contextTexts(h.socket).map((t) => '$t').join('\n');
      expect(texts.toLowerCase(), isNot(contains('raman')));
      expect(texts, contains('someone has a stress fracture'));
    });
    group('with a notebook open', () {
      ConversationTurn turn(String id, Speaker role, String text) =>
          ConversationTurn(
            turnId: id,
            role: role,
            text: text,
            createdAt: '2026-11-05T17:07:45.000Z',
            startedAt: '2026-11-05T17:07:45.000Z',
          );
      final said = [
        turn('t1', Speaker.user, 'Priya Raman called again.'),
        turn('t2', Speaker.assistant, 'How is Priya Raman doing?'),
      ];
      // The rows after an erase: text rewritten on the server.
      final erased = [
        turn('t1', Speaker.user, 'someone called again.'),
        turn('t2', Speaker.assistant, 'How is someone doing?'),
      ];

      test('a forget keeps the transcript\'s words; Lumen reads them redacted',
          () async {
        h = _Harness(state: _beforeForget(), history: said);
        await h.journal.enterNotebook(_notebookId);
        h.transcripts.turns = erased; // not read again without an erase
        h.commits.state = _afterForget();
        await h.journal.forgetEntity('priya-raman');
        expect(h.memory.erased, [false]);
        expect(h.journal.transcriptRows.map((r) => r.turn.text),
            contains('Priya Raman called again.'));
        await h.startLive();
        final texts = _contextTexts(h.socket).map((t) => '$t').join('\n');
        expect(texts, contains('someone called again.'));
        expect(texts.toLowerCase(), isNot(contains('raman')));
      });

      test('once the erase finishes, the saved turns are read as now stored',
          () async {
        h = _Harness(state: _beforeForget(), history: said);
        await h.journal.enterNotebook(_notebookId);
        h.commits.state = _afterForget();
        await h.journal.forgetEntity('priya-raman', eraseTranscripts: true);
        expect(h.memory.erased, [true]);
        // The forget doesn't wait for the erase (R35): the words are as said
        // until the erase's steps finish and it reloads them.
        expect(h.journal.transcriptRows.map((r) => r.turn.text),
            contains('Priya Raman called again.'));
        h.transcripts.turns = erased;
        await h.journal.reloadSavedTurns();
        final shown = h.journal.transcriptRows.map((r) => r.turn.text);
        expect(shown, contains('someone called again.'));
        expect(shown.join(' ').toLowerCase(), isNot(contains('raman')));
        await h.startLive();
        final texts = _contextTexts(h.socket).map((t) => '$t').join('\n');
        expect(texts, contains('someone called again.'));
        expect(texts.toLowerCase(), isNot(contains('raman')));
      });
    });
  });

  group('name swap (LM-55) across sessions', () {
    // S1's people are in the graph; S2 mentions them again.
    final s1 = _stateOf([
      _ent('priya-raman', 'Priya Raman', EntityType.person, description: 'My sister'),
      _ent('halvorsen-group', 'Halvorsen Group', EntityType.organization,
          description: 'Where I work'),
    ]);
    const utterance = 'Priya Raman has a stress fracture. Work at Halvorsen Group is busy.';

    PseudonymMap mapFor(JournalState s) => PseudonymMap(ownerId: 'u1')
      ..sync([
        for (final e in s.entities.values)
          if (PseudonymEntity.fromEntity(e) != null) PseudonymEntity.fromEntity(e)!,
      ], allNames: [for (final e in s.entities.values) e.name]);

    test('the extraction context recalls S1\'s people, the swap hides them, and the committed ids are real slugs',
        () {
      final context = compileExtractionContext(
        transcript: utterance,
        state: s1,
        retrievedEntityIds: const ['halvorsen-group'],
        recentTurns: const [],
      );
      expect(context.entities.map((e) => e.id), contains('priya-raman'));
      expect(context.entities.map((e) => e.id), contains('halvorsen-group'));

      final message = buildExtractionUserMessage(utterance, context);
      final map = mapFor(s1);
      final sent = map.dehydrate(message);
      expect(sent.roundTripOk, isTrue);
      expect(sent.text, isNot(contains('Priya')));
      expect(sent.text, isNot(contains('Raman')));
      expect(sent.text, isNot(contains('Halvorsen')));

      // A model that reuses the (fake) spellings it was given.
      final fakePerson = map.dehydrate('Priya Raman').text;
      final fakeOrg = map.dehydrate('Halvorsen Group').text;
      expect(slugify(fakePerson), isNot('priya-raman'));
      final modelPatch = {
        'entities': [
          {'name': fakePerson, 'type': 'person', 'description': 'Has a stress fracture'},
          {'name': fakeOrg, 'type': 'organization'},
        ],
        'relations': [
          {'source': fakePerson, 'target': fakeOrg, 'label': 'works_at'},
        ],
        'supersedes': <String>[],
      };
      final restored = jsonDecode(jsonEncode(map.rehydrateJson(modelPatch))) as Map<String, dynamic>;
      final patch = GraphPatch.fromJson(restored);
      final merged = merge_logic.merge(s1, utterance, patch);

      final change = merged.change.toJson();
      final committedIds = [for (final e in change['entities'] as List) (e as Map)['id']];
      expect(committedIds, containsAll(['priya-raman', 'halvorsen-group']));
      expect(merged.next.entities['priya-raman']!.mentions, 2,
          reason: 'S2 adds to S1\'s Priya, it does not create a second one');
      expect(merged.next.entities.length, 2, reason: 'no duplicate entities');
      final wire = change.toString();
      expect(wire, isNot(contains(fakePerson)));
      expect(wire, isNot(contains(fakeOrg)));
      expect(wire, contains('Priya Raman'));
    });

    test('a first-name-only mention still commits to the existing slug when the context lists her',
        () {
      final map = mapFor(s1);
      const text = 'Priya has a stress fracture.';
      final context = compileExtractionContext(
        transcript: text,
        state: s1,
        retrievedEntityIds: const ['priya-raman'],
        recentTurns: const [],
      );
      map.dehydrate(buildExtractionUserMessage(text, context));
      final fake = map.dehydrate('Priya Raman').text;
      final restored = jsonDecode(jsonEncode(map.rehydrateJson({
        'entities': [
          {'name': fake, 'type': 'person'}
        ],
        'relations': <Object>[],
        'supersedes': <String>[],
      }))) as Map<String, dynamic>;
      final merged = merge_logic.merge(s1, text, GraphPatch.fromJson(restored));
      expect(merged.next.entities.keys.toSet(), {'priya-raman', 'halvorsen-group'});
    });

    test('a brand-new notebook\'s extraction context recalls S1\'s people', () {
      // S2 is a new notebook: the server's snapshot of it is empty, and
      // extraction retrieval is notebook-scoped (journal_provider
      // _runDurableExtraction), so S1's people are not in `state`.
      final context = compileExtractionContext(
        transcript: utterance,
        state: JournalState.empty(),
        retrievedEntityIds: const ['priya-raman'],
        recentTurns: const [],
      );
      expect(context.entities.map((e) => e.id), contains('priya-raman'));
    },
        skip: 'FINDING-6: no cross-session entity context reaches extraction in a new '
            'notebook (get_notebook_snapshot is per notebook, retrieval scope is '
            'notebook). A first-name-only mention in S2 creates a separate entity.');

    test('forgetting removes the real name from the stored map, including the reserved word list',
        () {
      final map = mapFor(s1)..dehydrate(utterance);
      map.forget('priya-raman');
      expect(jsonEncode(map.toJson()).toLowerCase(), isNot(contains('raman')));
    });

    test('after forget the swap no longer masks her, and the server drops her on commit', () {
      final map = mapFor(s1)..forget('priya-raman');
      expect(map.dehydrate('Priya Raman called').text, 'Priya Raman called');
      final merged = merge_logic.merge(
        s1.copyWith(entities: {...s1.entities}..remove('priya-raman')),
        'Priya Raman called',
        GraphPatch.fromJson({
          'entities': [
            {'name': 'Priya Raman', 'type': 'person'}
          ],
          'relations': <Object>[],
          'supersedes': <String>[],
        }),
        suppressed: {'priya-raman'},
      );
      expect(merged.next.entities.containsKey('priya-raman'), isFalse,
          reason: 'the device honours the suppression it learned from suppressedIds');
    });
  });

  group('forget everywhere (LM-63)', () {
    test('saved turns reach Lumen as the server redacted them; the transcript keeps the words',
        () async {
      h = _Harness(
        state: _afterForget(entriesRedacted: true),
        history: [
          _turn('t1', Speaker.user, 'Priya Raman has a stress fracture.',
              contextText: 'someone has a stress fracture.'),
          _turn('t2', Speaker.assistant, 'How is Priya Raman now?',
              contextText: 'How is someone now?'),
        ],
      );
      await h.journal.enterNotebook(_notebookId);
      await h.startLive();
      final sent = jsonEncode(h.socket.sent).toLowerCase();
      expect(sent, isNot(contains('raman')));
      expect(sent, contains('someone has a stress fracture.'));
      expect(
        h.journal.transcriptRows.map((r) => r.turn.text),
        contains('Priya Raman has a stress fracture.'),
        reason: 'the transcript view shows what was said',
      );
    });

    test('a forget mid-session reconnects fresh, seeded without her', () async {
      h = _Harness(
        state: _beforeForget(),
        history: [
          _turn('t1', Speaker.user, 'Priya Raman called about the marathon.'),
          _turn('t2', Speaker.assistant, 'How is Priya Raman feeling?'),
        ],
      );
      await h.journal.enterNotebook(_notebookId);
      await h.startLive();
      expect(jsonEncode(h.socket.sent), contains('Raman'),
          reason: 'before the forget, the earlier conversation names her');
      final first = h.socket;
      final tokens = h.tokensMinted;

      h.commits.state = _afterForget(entriesRedacted: true);
      await h.journal.forgetEntity('priya-raman');
      await h.waitForSocket(2);
      expect(h.socket, isNot(same(first)));
      expect(h.socket.setup['session_resumption'], isEmpty,
          reason: 'no handle: nothing Gemini heard is carried over');
      expect(h.tokensMinted, greaterThan(tokens), reason: 'a new token');

      h.socket.serverSends({'setupComplete': <String, dynamic>{}});
      await _settle();
      final sent = jsonEncode(h.socket.sent);
      expect(sent.toLowerCase(), isNot(contains('raman')));
      expect(sent, contains('someone called about the marathon.'));
      expect(sent, contains('[graph summary]'));
      expect(
        h.journal.transcriptRows.map((r) => r.turn.text),
        contains('Priya Raman called about the marathon.'),
      );
    });

    test('a forget mid-session leaves no trace in the session state (EC-08)',
        () async {
      h = _Harness(state: _beforeForget());
      await h.journal.enterNotebook(_notebookId);
      await h.startLive();
      _userSays(h.socket, 'Priya Raman called about the marathon.');
      h.socket
        ..serverSends({
          'serverContent': {
            'outputTranscription': {
              'text': "How is Priya Raman feeling? I'll ask about Priya Raman tomorrow.",
              'finished': true,
            },
          },
        })
        ..serverSends({
          'serverContent': {'turnComplete': true},
        });
      await _settle();

      h.commits.state = _afterForget(entriesRedacted: true);
      await h.journal.forgetEntity('priya-raman');
      await h.waitForSocket(2);
      h.socket.serverSends({'setupComplete': <String, dynamic>{}});
      await _settle();

      final sent = jsonEncode(h.socket.sent);
      expect(sent.toLowerCase(), isNot(contains('raman')),
          reason: 'not in the turns, the working set or the session state');
      expect(sent, contains('How is someone feeling?'),
          reason: 'the open thread survives, with her name redacted');
    });

    test('after a forget, extraction and retrieval never carry her name', () async {
      h = _Harness(state: _beforeForget());
      await h.journal.enterNotebook(_notebookId);
      await h.startLive();
      _userSays(h.socket, 'I ran with Priya Raman yesterday.');
      await _settle();
      h.commits.state = _afterForget(entriesRedacted: true);
      await h.journal.forgetEntity('priya-raman');
      await h.waitForSocket(2);
      h.socket.serverSends({'setupComplete': <String, dynamic>{}});
      await _settle();

      _userSays(h.socket, 'PRIYA RAMAN called again, and Priya Nair too.');
      await _settle();
      final afterForget = h.extractor.texts.last;
      expect(afterForget, 'someone called again, and Priya Nair too.');
      expect(h.extractor.recent.last.toLowerCase(), isNot(contains('raman')));
      expect(h.retrievals.queries.last, 'someone called again, and Priya Nair too.');
      // LM-86: no sign of a forgotten person (a name of two or more words) is
      // written into the saved words afterwards.
      expect(h.transcripts.saved.map((t) => t.text),
          contains('someone called again, and Priya Nair too.'));
      expect(h.transcripts.saved.map((t) => t.text).last.toLowerCase(),
          isNot(contains('raman')));
    });

    test('the graph drops her duplicate under another id and ids that spell her', () async {
      final state = _beforeForget().copyWith(entities: {
        ..._beforeForget().entities,
        'e-1700000000000': _ent('e-1700000000000', 'Priya Raman', EntityType.person),
        'priya-raman-foundation':
            _ent('priya-raman-foundation', 'Priya Raman Foundation', EntityType.organization),
      });
      h = _Harness(state: state);
      await h.journal.enterNotebook(_notebookId);
      h.commits.failSnapshots = true;
      await h.journal.forgetEntity('priya-raman');
      final ids = h.container.read(journalProvider).entities.keys;
      expect(ids, isNot(contains('e-1700000000000')));
      expect(ids, isNot(contains('priya-raman-foundation')));
      expect(ids, containsAll(['halvorsen-group', 'city-marathon', 'priya-nair']));
      final names = h.container.read(journalProvider).entities.values.map((e) => e.name);
      expect(names.join(' ').toLowerCase(), isNot(contains('raman')));
    });
  });

  group('forget everywhere, fix round 1 (LM-63)', () {
    test('a forget survives a restart: the name said again reaches no request, graph or later context',
        () async {
      final store = MemoryStore();
      h = _Harness(state: _beforeForget(), forgottenStore: store);
      await h.journal.enterNotebook(_notebookId);
      h.commits.state = _afterForget(entriesRedacted: true);
      await h.journal.forgetEntity('priya-raman');
      await h.forgotten.flush();
      expect((store.saved ?? '').toLowerCase(), isNot(contains('priya')),
          reason: 'only keyed hashes are stored, never the name');
      expect((store.saved ?? '').toLowerCase(), isNot(contains('raman')));
      h.dispose();

      // The app restarts: a new container, nothing in memory.
      h = _Harness(state: _afterForget(entriesRedacted: true), forgottenStore: store);
      await h.journal.enterNotebook(_notebookId);
      await h.startLive();
      _userSays(h.socket, 'Priya Raman called again about her leg.');
      await _settle();
      expect(h.extractor.texts.last, 'someone called again about her leg.');
      expect(h.retrievals.queries.last, 'someone called again about her leg.');
      final graph = h.container.read(journalProvider);
      expect(graph.entities.values.map((e) => e.name).join(' ').toLowerCase(),
          isNot(contains('raman')));

      // A later context: the conversation is reopened from saved context.
      h.commits.state = _afterForget(entriesRedacted: true);
      await h.journal.forgetEntity('halvorsen-group', name: 'Halvorsen Group');
      await h.waitForSocket(2);
      h.socket.serverSends({'setupComplete': <String, dynamic>{}});
      await _settle();
      expect(jsonEncode(h.socket.sent).toLowerCase(), isNot(contains('raman')),
          reason: 'only the live echo of that turn heard her name');
      expect(h.journal.transcriptRows.map((r) => r.turn.text),
          contains('Priya Raman called again about her leg.'));
    });

    test('another account\'s forgotten names are not read', () async {
      final store = MemoryStore();
      final mine = ForgetRedactor(store: store, ownerId: () => 'user-1');
      await mine.ensureLoaded();
      mine.add('priya-raman', ['Priya Raman']);
      await mine.flush();
      final theirs = ForgetRedactor(store: store, ownerId: () => 'user-2');
      await theirs.ensureLoaded();
      expect(theirs.redact('Priya Raman'), 'Priya Raman');
      expect(store.saved, isNull, reason: 'discarded, not kept for later');
    });

    test('after a commit the server dropped ids from, the device adopts its snapshot', () async {
      h = _Harness(state: _afterForget(entriesRedacted: true));
      await h.journal.enterNotebook(_notebookId);
      await h.startLive();
      final server = _afterForget(entriesRedacted: true);
      h.commits.state = server.copyWith(entities: {
        ...server.entities,
        'someone-foundation': _ent('someone-foundation', 'someone Foundation', EntityType.organization),
      });
      h.extractor.next = GraphPatch.fromJson({
        'entities': [
          {'name': 'Priya Raman Foundation', 'type': 'organization'},
        ],
        'relations': <Object>[],
        'supersedes': <String>[],
      });
      h.commits.suppressNext = const ['priya-raman-foundation'];
      final reads = h.commits.snapshotReads;
      _userSays(h.socket, 'The Priya Raman Foundation paid for it.');
      await _settle();
      expect(h.commits.snapshotReads, greaterThan(reads));
      final ids = h.container.read(journalProvider).entities.keys;
      expect(ids, contains('someone-foundation'));
      expect(ids, isNot(contains('priya-raman-foundation')));
    });

    test('a forget while connecting still ends in a fresh conversation', () async {
      h = _Harness(state: _beforeForget(), history: [
        _turn('t1', Speaker.user, 'Priya Raman called about the marathon.'),
      ]);
      await h.journal.enterNotebook(_notebookId);
      h.commits.state = _afterForget(entriesRedacted: true);
      await h.startLive(beforeSetup: () {
        unawaited(h.journal.forgetEntity('priya-raman'));
      });
      await _settle();
      await h.waitForSocket(2);
      h.socket.serverSends({'setupComplete': <String, dynamic>{}});
      await _settle();
      expect(h.socket.setup['session_resumption'], isEmpty);
      expect(jsonEncode(h.socket.sent).toLowerCase(), isNot(contains('raman')));
    });
  });

  group('LM-130: extraction sees the user\'s memory from earlier sessions', () {
    final earlier = EarlierMemory.fromJson({
      'entities': [
        {
          'id': 'felix-navarro',
          'name': 'Felix Navarro',
          'type': 'person',
          'description': 'Physical therapist at Saint Corin',
          'mentions': 2,
          'firstSeen': '2026-11-01T10:00:00Z',
          'lastSeen': '2026-11-01T10:00:00Z',
        },
      ],
      'relations': <Object>[],
    });

    test('a session-2 turn mentioning Felix reuses felix-navarro', () async {
      h = _Harness();
      h.userGraph.graph = earlier;
      await h.journal.enterNotebook(_notebookId);
      await h.startLive();
      // The extractor was shown Felix Navarro, so it answers with that name.
      h.extractor.next = GraphPatch.fromJson({
        'entities': [
          {'name': 'Felix Navarro', 'type': 'other'},
          {'name': 'Saint Corin', 'type': 'organization'},
        ],
        'relations': [
          {'source': 'Felix Navarro', 'target': 'Saint Corin', 'label': 'works_at'},
        ],
        'supersedes': <String>[],
      });
      _userSays(h.socket, 'Felix moved to a new clinic this week.');
      await _settle();

      expect(h.extractor.states.last.entities.keys, contains('felix-navarro'));
      expect(h.retrievals.states.last!.entities.keys, contains('felix-navarro'));
      final ids = h.container.read(journalProvider).entities;
      expect(ids.keys, contains('felix-navarro'));
      expect(ids.keys, isNot(contains('felix')));
      expect(ids['felix-navarro']!.type, EntityType.person,
          reason: 'declared with its known type, not other');
      expect(h.userGraph.loads, 1);
      _userSays(h.socket, 'Felix called again.');
      await _settle();
      expect(h.userGraph.loads, 1, reason: 'read once per session');
    });

    test('a forgotten entity from an earlier session never appears in the request',
        () async {
      h = _Harness();
      h.userGraph.graph = earlier;
      await h.journal.enterNotebook(_notebookId);
      h.container.read(forgottenThisRunProvider).add('felix-navarro');
      await h.startLive();
      _userSays(h.socket, 'Felix Navarro moved to a new clinic.');
      await _settle();

      expect(h.extractor.states.last.entities.keys,
          isNot(contains('felix-navarro')));
      expect(h.retrievals.states.last!.entities.keys,
          isNot(contains('felix-navarro')));
    });

    test(
        'a Forget drops the person from the earlier memory at once, even when it cannot finish',
        () async {
      h = _Harness();
      h.userGraph.graph = earlier;
      await h.journal.enterNotebook(_notebookId);
      await h.startLive();
      await _settle();
      final cache = h.container.read(earlierMemoryCacheProvider);
      expect(cache.peek(_notebookId)!.entities.keys, contains('felix-navarro'));

      h.memory.fails = true;
      await expectLater(
        h.journal.forgetEntity('felix-navarro', name: 'Felix Navarro'),
        throwsA(isA<ForgetPendingException>()),
      );
      // Not on the server yet, but gone from what this phone may reuse.
      expect(cache.peek(_notebookId)!.entities.keys,
          isNot(contains('felix-navarro')));
      expect(cache.peek(_notebookId)!.relations.values
          .where((r) => r.source == 'felix-navarro'), isEmpty);
    });

    test(
        'after a relaunch, an unfinished Forget keeps the person out of the earlier memory, retrieval and extraction',
        () async {
      // The last run forgot Felix on this phone but could not reach the
      // server: the forgotten list and the unfinished marker were kept, and
      // get_user_graph still returns him. This run's in-memory lists are empty.
      h = _Harness();
      h.userGraph.graph = EarlierMemory.fromJson({
        'entities': [
          {'id': 'felix-navarro', 'name': 'Felix Navarro', 'type': 'person',
           'description': 'Physical therapist at Saint Corin'},
          {'id': 'saint-corin', 'name': 'Saint Corin', 'type': 'organization'},
        ],
        'relations': [
          {'id': 'felix-navarro__works_at__saint-corin', 'source': 'felix-navarro',
           'target': 'saint-corin', 'label': 'works_at'},
        ],
      });
      await h.forgotten.ensureLoaded();
      h.forgotten.add('felix-navarro', ['Felix Navarro']);
      await h.unfinished.add(const UnfinishedForget(
          entityId: 'felix-navarro', names: ['Felix Navarro']));

      await h.journal.enterNotebook(_notebookId);
      await h.startLive();
      await _settle();
      final cache = h.container.read(earlierMemoryCacheProvider);
      expect(cache.peek(_notebookId)!.entities.keys, ['saint-corin'],
          reason: 'the cache is filtered against the forgotten list');
      expect(cache.peek(_notebookId)!.relations, isEmpty);

      _userSays(h.socket, 'Felix Navarro moved to a new clinic.');
      await _settle();
      for (final view in [
        h.extractor.states.last,
        h.retrievals.states.last!,
      ]) {
        expect(view.entities.keys, isNot(contains('felix-navarro')));
        expect(view.entities.keys, contains('saint-corin'));
        expect(view.relations, isEmpty);
        expect(view.entities.values.map((e) => '${e.name} ${e.description}').join(' '),
            isNot(contains('Felix')));
      }

      // The Forget is finished now; he stays out.
      expect(await h.journal.resumeUnfinishedForgets(), 1);
      expect(h.memory.forgotten, ['felix-navarro']);
      expect(await h.unfinished.list(), isEmpty);
      expect(cache.peek(_notebookId)!.entities.keys,
          isNot(contains('felix-navarro')));
    });

    test('a failing get_user_graph leaves behaviour as it was', () async {
      h = _Harness();
      h.userGraph.fails = true;
      await h.journal.enterNotebook(_notebookId);
      await h.startLive();
      h.extractor.next = GraphPatch.fromJson({
        'entities': [
          {'name': 'Felix', 'type': 'person'},
        ],
        'relations': <Object>[],
        'supersedes': <String>[],
      });
      _userSays(h.socket, 'Felix moved to a new clinic this week.');
      await _settle();

      expect(h.extractor.states.last.entities, isEmpty);
      expect(h.container.read(journalProvider).entities.keys, ['felix']);
    });

    test('the load starts with the session, before any turn', () async {
      h = _Harness();
      h.userGraph.graph = earlier;
      await h.journal.enterNotebook(_notebookId);
      await h.startLive();
      await _settle();
      expect(h.userGraph.loads, 1);
      expect(h.extractor.texts, isEmpty);
      expect(h.container.read(earlierMemoryCacheProvider).peek(_notebookId),
          isNotNull);
    });

    test('a failed load is retried on a later turn, not for the whole session',
        () async {
      h = _Harness();
      h.userGraph.fails = true;
      h.userGraph.graph = earlier;
      await h.journal.enterNotebook(_notebookId);
      await h.startLive();
      _userSays(h.socket, 'Felix Navarro moved to a new clinic.');
      await _settle();
      expect(h.extractor.states.last.entities, isEmpty,
          reason: 'the first turn went without it');

      h.userGraph.fails = false;
      _userSays(h.socket, 'Felix Navarro called me again today.');
      await _settle();
      expect(h.extractor.states.last.entities.keys, contains('felix-navarro'));
    });

    test('forgetting someone drops them from the held memory', () async {
      h = _Harness();
      h.userGraph.graph = EarlierMemory.fromJson({
        'entities': [
          {'id': 'felix-navarro', 'name': 'Felix Navarro', 'type': 'person'},
          {'id': 'saint-corin', 'name': 'Saint Corin', 'type': 'organization'},
        ],
        'relations': [
          {
            'id': 'felix-navarro__works_at__saint-corin',
            'source': 'felix-navarro',
            'target': 'saint-corin',
            'label': 'works_at'
          },
        ],
      });
      await h.journal.enterNotebook(_notebookId);
      await h.startLive();
      await _settle();
      await h.journal.forgetEntity('felix-navarro', name: 'Felix Navarro');
      final held = h.container.read(earlierMemoryCacheProvider).peek(_notebookId)!;
      expect(held.entities.keys, ['saint-corin']);
      expect(held.relations, isEmpty);
    });

    test('what merge may reuse leaves out a name the user forgot', () async {
      h = _Harness();
      h.userGraph.graph = EarlierMemory.fromJson({
        'entities': [
          {
            'id': 'priya-raman',
            'name': 'Priya Raman',
            'type': 'person',
            'description': 'Marathon runner',
          },
        ],
        'relations': <Object>[],
      });
      await h.journal.enterNotebook(_notebookId);
      await h.forgotten.ensureLoaded();
      h.forgotten.add('priya-raman', ['Priya Raman']);
      await h.startLive();
      h.extractor.next = GraphPatch.fromJson({
        'entities': [
          {'name': 'marathon', 'type': 'event'},
        ],
        'relations': [
          {'source': 'Priya Raman', 'target': 'marathon', 'label': 'ran'},
        ],
        'supersedes': <String>[],
      });
      _userSays(h.socket, 'A friend ran the marathon last week.');
      await _settle();
      // With #62's merge rules the forgotten list (the redactor) covers the
      // merge too: a relation naming her is skipped, so she is not declared
      // at all, let alone with her earlier-session details.
      final after = h.container.read(journalProvider);
      expect(after.entities['priya-raman'], isNull);
      expect(after.entities.values.where((e) => e.name.contains('Priya')),
          isEmpty);
      expect(
          after.entities.values
              .where((e) => e.description == 'Marathon runner'),
          isEmpty);
      expect(
          after.relations.values.where(
              (r) => r.source == 'priya-raman' || r.target == 'priya-raman'),
          isEmpty);
    });

    test('off the record, the earlier graph is neither fetched nor synced',
        () async {
      h = _Harness();
      h.userGraph.graph = earlier;
      await h.journal.enterNotebook(_notebookId, offTheRecord: true);
      await h.startLive();
      _userSays(h.socket, 'Felix Navarro moved to a new clinic.');
      await _settle();
      expect(h.userGraph.loads, 0);
    });

    test('a notebook that is not open never starts a load', () async {
      h = _Harness();
      h.userGraph.graph = earlier;
      await h.journal.enterNotebook(_notebookId);
      await h.startLive();
      await _settle();
      expect(h.userGraph.loads, 1);
      final cache = h.container.read(earlierMemoryCacheProvider);
      expect(await h.journal.earlierMemoryForTest('some-other-notebook'), isNull);
      expect(h.userGraph.loads, 1);
      expect(cache.peek(_notebookId), isNotNull);
    });

    test('forgetting someone also blocks the other ids they go by', () async {
      h = _Harness();
      h.userGraph.graph = EarlierMemory.fromJson({
        'entities': [
          {'id': 'felix-navarro', 'name': 'Felix Navarro', 'type': 'person'},
          {'id': 'felix-n', 'name': 'Felix N', 'type': 'person'},
        ],
        'relations': <Object>[],
      });
      await h.journal.enterNotebook(_notebookId);
      await h.startLive();
      await _settle();
      await h.journal.forgetEntity('felix-navarro', name: 'Felix N');
      expect(h.journal.suppressedEntityIds, containsAll(['felix-navarro', 'felix-n']));
    });
  });
}
