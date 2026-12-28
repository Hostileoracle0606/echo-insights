// Phase 2 of the voice session lifecycle plan, end to end through the real
// JournalNotifier and GeminiLiveClient: only the socket, the microphone, the
// speaker and the token source are fakes.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/audio/audio_output.dart';
import 'package:lumen/audio/pcm_capture.dart';
import 'package:lumen/audio/pcm_player.dart';
import 'package:lumen/logic/resume_context.dart';
import 'package:lumen/logic/turn_state.dart' hide CommitCommitted;
import 'package:lumen/models/entity.dart';
import 'package:lumen/models/follow_up.dart';
import 'package:lumen/models/graph_patch.dart';
import 'package:lumen/models/journal_entry.dart';
import 'package:lumen/models/journal_state.dart';
import 'package:lumen/models/session_brief.dart';
import 'package:lumen/models/session_card.dart';
import 'package:lumen/providers/journal_provider.dart';
import 'package:lumen/providers/leaving_notebooks_provider.dart';
import 'package:lumen/providers/opening_prep_provider.dart';
import 'package:lumen/providers/supabase_provider.dart';
import 'package:lumen/providers/voice_services_provider.dart';
import 'package:lumen/services/extract_graph_service.dart';
import 'package:lumen/services/extraction_context.dart';
import 'package:lumen/services/gemini_live_client.dart';
import 'package:lumen/services/live_credentials.dart';
import 'package:lumen/services/notebook_commit_service.dart';
import 'package:lumen/services/notebook_runtime_service.dart';
import 'package:lumen/services/retrieve_memory_service.dart';
import 'package:lumen/services/session_brief_service.dart';
import 'package:lumen/services/session_card_service.dart';
import 'package:lumen/services/supabase_service.dart';
import 'package:lumen/services/transcript_store.dart';
import 'package:lumen/services/turn_journal_service.dart';

import 'support/fake_live_socket.dart';

const _notebookId = '8e03b8f4-4f20-4df3-8398-d854adc32b14';
const _otherNotebookId = '5c1d2a9e-7b3f-4e8a-9d61-0f2b7c4e8a13';

class _FakeMic implements MicCapture {
  void Function(Uint8List)? _onChunk;
  bool allowed = true;
  int starts = 0;
  int stops = 0;
  bool get recording => _onChunk != null;

  void speak(int n) => _onChunk?.call(Uint8List.fromList([n, n]));

  @override
  Future<bool> hasPermission() async => allowed;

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
  final JournalState state;
  int commits = 0;

  @override
  Future<NotebookSnapshot?> getNotebookSnapshot(String notebookId) async =>
      NotebookSnapshot(notebookId: notebookId, revision: 3, state: state);

  // Commits succeed, so the durable queue keeps moving past each turn.
  @override
  Future<CommitOutcome> commitNotebook({
    required String notebookId,
    required int expectedRevision,
    required String requestId,
    required NotebookChange change,
  }) async {
    commits += 1;
    return CommitCommitted(
      requestId: requestId,
      revision: expectedRevision + 1,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeTurnJournal implements TurnJournalService {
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

  /// When set, each extraction waits for it (a slow model call).
  Completer<void>? hold;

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
    await hold?.future;
    return GraphPatch.empty();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _NoMemory implements RetrieveMemoryService {
  @override
  Future<MemoryRetrieval> retrieveResult({
    required String query,
    required String notebookId,
    String? question,
    JournalState? state,
    RetrievalScope scope = RetrievalScope.notebook,
    Duration? timeout,
  }) async =>
      MemoryRetrieval.empty;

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
  final List<ConversationTurn> turns;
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

/// Records notebooks marked ended; any other Supabase call fails the test.
class _EndingNotebooks implements SupabaseService {
  final ended = <String>[];

  /// When set, ending a notebook throws it.
  Object? failWith;

  @override
  Future<void> endNotebook(String notebookId) async {
    if (failWith != null) throw failWith!;
    ended.add(notebookId);
  }

  final removed = <String>[];

  @override
  Future<bool> deleteEmptyNotebook(String notebookId) async {
    removed.add(notebookId);
    return true;
  }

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

// Recent at run time: a brief over sessionBriefMaxAge (21 days) is stale.
final _briefAt = DateTime.now().toUtc().subtract(const Duration(days: 1));

SessionBrief _brief() => SessionBrief(
      focus: const ['Maya', 'the move'],
      openingThread: 'how the move to Lisbon went',
      openingLine: 'Hey, welcome back. How did the move to Lisbon go?',
      createdAt: _briefAt,
      playedAt: null,
      pcm: Uint8List(24000), // 0.5 s at 24 kHz
      sampleRate: 24000,
    );

class _Harness {
  _Harness({
    JournalState? state,
    List<ConversationTurn> history = const [],
    Duration openingTimeout = const Duration(seconds: 10),
    SupabaseService? supabase,
  })  : transcripts = _FakeTranscripts(history),
        commits = _FakeCommits(state ?? JournalState.empty()) {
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
      retrieveMemoryServiceProvider.overrideWithValue(_NoMemory()),
      turnJournalServiceProvider.overrideWithValue(_FakeTurnJournal()),
      transcriptStoreProvider.overrideWithValue(transcripts),
      openingTimeoutProvider.overrideWithValue(openingTimeout),
      supabaseServiceProvider
          .overrideWithValue(supabase ?? _NoNotebookInserts()),
      sessionCardServiceProvider.overrideWithValue(cards),
      sessionBriefServiceProvider.overrideWithValue(briefs),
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
  final extractor = _FakeExtractor();
  final cards = _FakeCards();
  final briefs = _FakeBriefs();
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

List<String> _toolNames(List<Map<String, dynamic>> tools) => [
      for (final tool in tools)
        for (final declaration in tool['function_declarations'] as List)
          (declaration as Map)['name'] as String,
    ];

JournalEntry _entry(String text) => JournalEntry(
      id: 'entry-1',
      text: text,
      createdAt: DateTime.utc(2026, 9, 20, 12),
      entityIds: const [],
      relationIds: const [],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Harness h;
  tearDown(() => h.dispose());

  test('without the microphone: typed, and the microphone can come later',
      () async {
    h = _Harness();
    h.mic.allowed = false;
    final entering = h.journal.enterNotebook(_notebookId);
    await h.waitForSocket(1);
    h.socket.serverSends({'setupComplete': <String, dynamic>{}});
    expect((await entering).succeeded, isTrue);
    expect(h.journal.status, SessionStatus.paused);
    expect(h.journal.withoutMic, isTrue);
    expect(h.mic.starts, 0);
    expect(h.journal.sendTypedTurn('I saw Maya.'), isTrue);

    expect((await h.journal.resumeMic()).succeeded, isTrue);
    expect(h.journal.withoutMic, isTrue, reason: 'still not allowed');

    h.mic.allowed = true;
    expect((await h.journal.resumeMic()).succeeded, isTrue);
    expect(h.journal.status, SessionStatus.live);
    expect(h.mic.recording, isTrue);
    expect(h.sockets, hasLength(1), reason: 'the same conversation');
  });

  test('only Lumen\'s greeting: nothing is saved and the notebook goes',
      () async {
    final notebooks = _EndingNotebooks();
    h = _Harness(supabase: notebooks);
    final entering = h.journal.enterNotebook(_notebookId);
    await h.waitForSocket(1);
    h.socket.serverSends({'setupComplete': <String, dynamic>{}});
    await entering;
    expect(h.journal.transcriptRows, isNotEmpty, reason: 'the greeting');

    final left = await h.journal.leaveNotebook();
    expect(left.nothingSaved, isTrue);
    expect(notebooks.removed, [_notebookId]);
    expect(notebooks.ended, isEmpty);
    expect(h.transcripts.saved, isEmpty);
    expect(h.cards.closed, isEmpty);
  });

  test('a session never creates a notebook: no notebook, no session', () async {
    h = _Harness();

    final result = await h.journal.startSession();

    expect(result.succeeded, isFalse);
    expect(h.journal.status, SessionStatus.idle);
    expect(h.sockets, isEmpty);
    expect(h.mic.starts, 0);
  });

  test('a new notebook opens with Lumen joining, then greets', () async {
    h = _Harness();

    final entering = h.journal.enterNotebook(_notebookId);
    await h.waitForSocket(1);
    expect(h.journal.joining, JoiningPhase.joining);
    h.socket.serverSends({'setupComplete': <String, dynamic>{}});
    final result = await entering;

    expect(result.succeeded, isTrue);
    expect(h.journal.joining, JoiningPhase.none);
    expect(h.journal.status, SessionStatus.live);
    // Gemini gets the graph summary up front, as context before its first
    // reply (the only time gemini-3.1-flash-live reads client_content), so
    // it never has to stop and ask for it with a tool call.
    // Unknown account state at the tap: the returning clip, and Gemini is
    // told its exact words ahead of the summary.
    final context = _contextTexts(h.socket).single as String;
    expect(context,
        startsWith('[opening said] "${_bundledText('lumen_returning')}"\n'));
    expect(context, isNot(contains('[session brief]')));
    expect(context.split('\n').last, startsWith('[graph summary] '));
    expect(_toolNames(JournalNotifier.liveTools),
        ['get_relevant_memory', 'get_questions', 'correct_memory']);
    expect(
      h.journal.transcriptRows
          .where((row) => row.turn.turnId.startsWith('lumen-greeting')),
      hasLength(1),
      reason: 'the bundled greeting is Lumen\'s opening',
    );
  });

  test('a usable brief opens the session and Gemini is told what was said',
      () async {
    h = _Harness();
    final brief = _brief();
    h.briefs.state = SessionOpeningState(returning: true, brief: brief);
    await h.prep.refresh();

    final entering = h.journal.enterNotebook(_notebookId);
    await h.waitForSocket(1);
    h.socket.serverSends({'setupComplete': <String, dynamic>{}});
    expect((await entering).succeeded, isTrue);

    final context = _contextTexts(h.socket).single as String;
    expect(context, startsWith('[opening said] "${brief.openingLine}"\n'));
    expect(
      context,
      contains('[session brief] {"focus":["Maya","the move"],'
          '"openingThread":"how the move to Lisbon went",'
          '"alreadyRaised":false}'),
    );
    expect(context.split('\n').last, startsWith('[graph summary] '));
    expect(
      [
        for (final row in h.journal.transcriptRows)
          if (row.turn.turnId.startsWith('lumen-greeting')) row.turn.text,
      ],
      [brief.openingLine],
    );
    await Future<void>.delayed(Duration.zero);
    expect(h.briefs.played, [brief.createdAt]);
    expect(h.prep.current!.brief!.playedAt, isNotNull,
        reason: 'this device sees it played before the next refresh');
  });

  test('without the sign-in state yet, the returning clip plays', () async {
    h = _Harness();
    await h.prep.refresh(); // fails: current stays null

    final entering = h.journal.enterNotebook(_notebookId);
    await h.waitForSocket(1);
    h.socket.serverSends({'setupComplete': <String, dynamic>{}});
    expect((await entering).succeeded, isTrue);

    expect(h.prep.current, isNull);
    expect(
      _contextTexts(h.socket).single,
      startsWith('[opening said] "${_bundledText('lumen_returning')}"\n'),
    );
    await Future<void>.delayed(Duration.zero);
    expect(h.briefs.played, isEmpty);
  });

  test('a played brief is not replayed: fallback, and it was already raised',
      () async {
    h = _Harness();
    final brief = _brief().copyWith(playedAt: DateTime.utc(2026, 10, 28));
    h.briefs.state = SessionOpeningState(returning: true, brief: brief);
    await h.prep.refresh();

    final entering = h.journal.enterNotebook(_notebookId);
    await h.waitForSocket(1);
    h.socket.serverSends({'setupComplete': <String, dynamic>{}});
    expect((await entering).succeeded, isTrue);

    final context = _contextTexts(h.socket).single as String;
    expect(context,
        startsWith('[opening said] "${_bundledText('lumen_returning')}"\n'));
    expect(context, contains('"alreadyRaised":true}'));
    await Future<void>.delayed(Duration.zero);
    expect(h.briefs.played, isEmpty);
  });

  test('an account signed up in this run hears the intro, once', () async {
    h = _Harness();
    h.prep.markNewAccount();

    final entering = h.journal.enterNotebook(_notebookId);
    await h.waitForSocket(1);
    h.socket.serverSends({'setupComplete': <String, dynamic>{}});
    expect((await entering).succeeded, isTrue);

    expect(
      _contextTexts(h.socket).single,
      startsWith('[opening said] "${_bundledText('lumen_opening')}"\n'),
    );
    expect(h.prep.knownNewAccount, isFalse,
        reason: 'the intro played: the next session is not a first one');
    await Future<void>.delayed(Duration.zero);
    expect(h.briefs.played, isEmpty);
  });

  test('an old notebook records from the tap, seeds context, then the audio',
      () async {
    h = _Harness(
      state: JournalState.empty().copyWith(entries: [_entry('I met Maya.')]),
    );
    await h.journal.enterNotebook(_notebookId);

    final starting = h.journal.startSession();
    await Future<void>.delayed(Duration.zero);
    // Spoken while Lumen is still connecting: nothing may be lost, and the
    // dock gives the user the floor rather than "Lumen · Connecting".
    expect(h.journal.status, SessionStatus.connecting);
    expect(h.journal.openingInProgress, isFalse);
    h.mic.speak(1);
    await h.waitForSocket(1);
    h.mic.speak(2);
    h.socket.serverSends({'setupComplete': <String, dynamic>{}});
    expect((await starting).succeeded, isTrue);
    h.mic.speak(3);

    expect(h.journal.openingInProgress, isFalse, reason: 'no greeting');
    expect(
      h.journal.transcriptRows
          .where((row) => row.turn.turnId.startsWith('lumen-greeting')),
      isEmpty,
    );
    expect(h.socket.kindsAfterSetup.first, 'client_content');
    expect(_contextTexts(h.socket),
        [startsWith('[graph summary] '), 'I met Maya.', resumeNote]);
    expect(_contextTexts(h.socket).first, isNot(contains('[opening said]')));
    expect(_contextTexts(h.socket).first, contains('"entityCount"'));
    expect(h.socket.sentAudioBytes, [1, 1, 2, 2, 3, 3]);
  });

  test('the mic pauses and resumes on the same connection', () async {
    h = _Harness(
      state: JournalState.empty().copyWith(entries: [_entry('Earlier.')]),
    );
    await h.journal.enterNotebook(_notebookId);
    await h.startLive();

    await h.journal.pauseMic();
    expect(h.journal.status, SessionStatus.paused);
    expect(h.mic.recording, isFalse);
    expect(h.socket.sent.last, {
      'realtime_input': {'audio_stream_end': true},
    });

    final resumed = await h.journal.resumeMic();
    expect(resumed.succeeded, isTrue);
    expect(h.journal.status, SessionStatus.live);
    expect(h.mic.recording, isTrue);
    h.mic.speak(9);
    expect(h.socket.sentAudioBytes.last, 9);
    expect(h.sockets, hasLength(1), reason: 'no reconnect for a pause');
    expect(h.tokensMinted, 2, reason: 'one taken at the tap, one held');
  });

  test('goAway reconnects by handle with the same token, state unchanged',
      () async {
    h = _Harness(
      state: JournalState.empty().copyWith(entries: [_entry('Earlier.')]),
    );
    await h.journal.enterNotebook(_notebookId);
    await h.startLive();
    final first = h.socket;
    first.serverSends({
      'sessionResumptionUpdate': {'newHandle': 'handle-1', 'resumable': true},
    });
    await Future<void>.delayed(Duration.zero);
    final minted = h.tokensMinted;

    first.serverSends({
      'goAway': {'timeLeft': '10s'},
    });
    await h.waitForSocket(2);
    expect(h.journal.reconnecting, isTrue);
    h.mic.speak(5); // said during the reconnect
    h.socket.serverSends({'setupComplete': <String, dynamic>{}});
    for (var i = 0; i < 20 && h.journal.reconnecting; i++) {
      await Future<void>.delayed(Duration.zero);
    }

    expect(h.journal.reconnecting, isFalse);
    expect(h.journal.status, SessionStatus.live);
    expect(h.socket.setup['session_resumption'], {'handle': 'handle-1'});
    expect(h.socket.uri.queryParameters['access_token'],
        first.uri.queryParameters['access_token']);
    expect(h.tokensMinted, minted, reason: 'no new token inside 30 min');
    expect(h.socket.kindsAfterSetup, isNot(contains('client_content')),
        reason: 'context stays on Gemini\'s side');
    expect(h.socket.sentAudioBytes, [5, 5]);
  });

  test('a connection lost while paused comes back on resume', () async {
    h = _Harness(
      state: JournalState.empty().copyWith(entries: [_entry('Earlier.')]),
    );
    await h.journal.enterNotebook(_notebookId);
    await h.startLive();
    h.socket.serverSends({
      'sessionResumptionUpdate': {'newHandle': 'handle-2', 'resumable': true},
    });
    await h.journal.pauseMic();

    h.socket.serverCloses();
    await Future<void>.delayed(Duration.zero);
    expect(h.journal.status, SessionStatus.paused, reason: 'no error shown');
    expect(h.sockets, hasLength(1));

    final resuming = h.journal.resumeMic();
    await h.waitForSocket(2);
    h.socket.serverSends({'setupComplete': <String, dynamic>{}});
    expect((await resuming).succeeded, isTrue);
    expect(h.journal.status, SessionStatus.live);
    expect(h.socket.setup['session_resumption'], {'handle': 'handle-2'});
  });

  test('End ends the voice session but keeps the notebook open', () async {
    h = _Harness(
      state: JournalState.empty().copyWith(entries: [_entry('Earlier.')]),
    );
    await h.journal.enterNotebook(_notebookId);
    await h.startLive();

    final ended = await h.journal.endSession();
    expect(ended.succeeded, isTrue);
    expect(h.journal.status, SessionStatus.idle);
    expect(h.mic.recording, isFalse);
    expect(h.socket.sinkImpl.closed, isTrue);
    expect(h.cards.closed, isEmpty, reason: 'a resumable session is not over');

    // The next tap continues in the same notebook.
    final again = await h.startLive();
    expect(again.succeeded, isTrue);
    expect(h.sockets, hasLength(2));
    expect(h.socket.kindsAfterSetup.first, 'client_content');
  });

  test('leaving a notebook asks for its card without waiting for it', () async {
    final notebooks = _EndingNotebooks();
    h = _Harness(
      state: JournalState.empty().copyWith(entries: [_entry('Earlier.')]),
      supabase: notebooks,
    );
    final never = Completer<SessionCard?>();
    h.cards.onClose = (_) => never.future;
    await h.journal.enterNotebook(_notebookId);
    await h.startLive();

    final left = await h.journal.leaveNotebook();

    expect(left.succeeded, isTrue);
    expect(h.journal.status, SessionStatus.idle);
    expect(notebooks.ended, [_notebookId]);
    expect(h.cards.closed, [_notebookId]);
  });

  for (final (name, failure)
      in <(String, Future<SessionCard?> Function(String))>[
    ('throws', (_) => throw StateError('runtime not configured')),
    (
      'fails',
      (_) => Future<SessionCard?>.error(
            const SessionCardException('down', statusCode: 503),
          ),
    ),
  ]) {
    test('leaving still succeeds when writing the card $name', () async {
      final notebooks = _EndingNotebooks();
      h = _Harness(
        state: JournalState.empty().copyWith(entries: [_entry('Earlier.')]),
        supabase: notebooks,
      );
      h.cards.onClose = failure;
      await h.journal.enterNotebook(_notebookId);
      await h.startLive();

      final left = await h.journal.leaveNotebook();
      await Future<void>.delayed(Duration.zero);

      expect(left.succeeded, isTrue);
      expect(h.journal.status, SessionStatus.idle);
      expect(notebooks.ended, [_notebookId]);
      expect(h.cards.closed, [_notebookId]);
    });
  }

  /// The user says something; its extraction model call is still running.
  Future<void> speakWithSlowExtraction() async {
    h.extractor.hold = Completer<void>();
    h.socket
      ..serverSends({
        'serverContent': {
          'inputTranscription': {
            'text': 'I finished the Atlas draft.',
            'finished': true,
          },
        },
      })
      ..serverSends({
        'serverContent': {'turnComplete': true},
      });
    for (var i = 0; i < 400 && h.extractor.texts.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(h.extractor.texts, ['I finished the Atlas draft.']);
  }

  test(
      'leaving for the card returns once the transport is closed; the drain, '
      'ending and final card finish in the background', () async {
    final notebooks = _EndingNotebooks();
    h = _Harness(
      state: JournalState.empty().copyWith(entries: [_entry('Earlier.')]),
      supabase: notebooks,
    );
    await h.journal.enterNotebook(_notebookId);
    await h.startLive();
    await speakWithSlowExtraction();

    final left = await h.journal.leaveNotebookForCard();

    expect(left.succeeded, isTrue);
    expect(h.mic.stops, greaterThan(0), reason: 'the mic is closed');
    expect(notebooks.ended, isEmpty, reason: 'the drain is still running');
    expect(h.cards.closed, isEmpty,
        reason: 'no final card from a stale revision');
    final leaving = h.container.read(leavingNotebooksProvider);
    final pending = leaving.pending(_notebookId);
    expect(pending, isNotNull);

    h.extractor.hold!.complete();
    await pending;

    expect(notebooks.ended, [_notebookId]);
    expect(h.cards.closed, [_notebookId]);
    expect(h.journal.status, SessionStatus.idle);
    expect(leaving.pending(_notebookId), isNull);
  });

  test(
      'a leave that fails after the card shows fails its pending future; '
      'retrying leaves again', () async {
    final notebooks = _EndingNotebooks()..failWith = StateError('offline');
    h = _Harness(
      state: JournalState.empty().copyWith(entries: [_entry('Earlier.')]),
      supabase: notebooks,
    );
    await h.journal.enterNotebook(_notebookId);
    await h.startLive();

    final left = await h.journal.leaveNotebookForCard();
    expect(left.succeeded, isTrue);

    final leaving = h.container.read(leavingNotebooksProvider);
    LeaveIncomplete? failure;
    try {
      await leaving.pending(_notebookId);
    } on LeaveIncomplete catch (error) {
      failure = error;
    }
    expect(failure, isNotNull);
    expect(h.journal.status, SessionStatus.error);
    expect(h.cards.closed, isEmpty);

    notebooks.failWith = null;
    await failure!.retry();
    await leaving.pending(_notebookId);

    expect(notebooks.ended, [_notebookId]);
    expect(h.cards.closed, [_notebookId]);
    expect(h.journal.status, SessionStatus.idle);
  });

  test('leaving asks for the next session brief, then reloads it', () async {
    h = _Harness(
      state: JournalState.empty().copyWith(entries: [_entry('Earlier.')]),
      supabase: _EndingNotebooks(),
    );
    final briefWritten = Completer<void>();
    h.briefs.onRequest = (_) => briefWritten.future;
    await h.journal.enterNotebook(_notebookId);
    await h.startLive();
    final loadsBefore = h.briefs.loads;

    final left = await h.journal.leaveNotebook();

    expect(left.succeeded, isTrue, reason: 'leaving never waits on the brief');
    expect(h.briefs.requested, [_notebookId]);
    expect(h.cards.closed, [_notebookId], reason: 'in parallel with the card');
    expect(h.briefs.loads, loadsBefore);
    briefWritten.complete();
    await Future<void>.delayed(Duration.zero);
    expect(h.briefs.loads, loadsBefore + 1);
  });

  test('leaving still succeeds when asking for the brief fails', () async {
    final notebooks = _EndingNotebooks();
    h = _Harness(
      state: JournalState.empty().copyWith(entries: [_entry('Earlier.')]),
      supabase: notebooks,
    );
    h.briefs.onRequest =
        (_) => Future<void>.error(const SessionBriefException('down'));
    await h.journal.enterNotebook(_notebookId);
    await h.startLive();
    final loadsBefore = h.briefs.loads;

    final left = await h.journal.leaveNotebook();
    await Future<void>.delayed(Duration.zero);

    expect(left.succeeded, isTrue);
    expect(notebooks.ended, [_notebookId]);
    expect(h.briefs.requested, [_notebookId]);
    expect(h.cards.closed, [_notebookId]);
    expect(h.briefs.loads, loadsBefore + 1,
        reason: "the server's view still reloads when the brief fails");
  });

  /// A fresh account: the intro opens the first notebook, the user says
  /// something, then leaves while the server still reports a new account.
  Future<void> firstSessionThenLeave(
      Future<void> Function(String notebookId) onRequest) async {
    h = _Harness(supabase: _EndingNotebooks());
    h.briefs.state = const SessionOpeningState(returning: false, brief: null);
    h.briefs.onRequest = onRequest;
    h.prep.markNewAccount();
    await h.prep.refresh();

    final entering = h.journal.enterNotebook(_notebookId);
    await h.waitForSocket(1);
    h.socket.serverSends({'setupComplete': <String, dynamic>{}});
    expect((await entering).succeeded, isTrue);
    expect(
      _contextTexts(h.socket).single,
      startsWith('[opening said] "${_bundledText('lumen_opening')}"\n'),
    );
    h.socket
      ..serverSends({
        'serverContent': {
          'inputTranscription': {
            'text': 'I started a new job.',
            'finished': true
          },
        },
      })
      ..serverSends({
        'serverContent': {'turnComplete': true},
      });
    // The greeting is saved first; wait for the user's turn.
    for (var i = 0;
        i < 50 && !h.transcripts.saved.any((t) => t.role == Speaker.user);
        i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(h.transcripts.saved.map((t) => t.role), contains(Speaker.user));

    expect((await h.journal.leaveNotebook()).succeeded, isTrue);
    await Future<void>.delayed(Duration.zero);
    expect(h.briefs.requested, [_notebookId]);
  }

  Future<String> nextNotebookOpening() async {
    final entering = h.journal.enterNotebook(_otherNotebookId);
    await h.waitForSocket(2);
    h.socket.serverSends({'setupComplete': <String, dynamic>{}});
    expect((await entering).succeeded, isTrue);
    return _contextTexts(h.socket).single as String;
  }

  test(
      'after a first session with speech, a failed brief still means the '
      'fallback next, not the intro', () async {
    await firstSessionThenLeave(
        (_) => Future<void>.error(const SessionBriefException('down')));
    // The reload after the failure still says "new" (server lag); the
    // device knows better.
    expect(h.prep.current!.returning, isTrue);

    expect(
      await nextNotebookOpening(),
      startsWith('[opening said] "${_bundledText('lumen_returning')}"\n'),
    );
  });

  test(
      'after a first session with speech, a slow brief still means the '
      'fallback next, not the intro', () async {
    final never = Completer<void>();
    await firstSessionThenLeave((_) => never.future);

    expect(
      await nextNotebookOpening(),
      startsWith('[opening said] "${_bundledText('lumen_returning')}"\n'),
    );
  });

  test('a brief 21+ days old is neither played nor sent to Gemini', () async {
    h = _Harness();
    final stale = SessionBrief(
      focus: const ['Maya'],
      openingThread: 'how the move to Lisbon went',
      openingLine: 'Hey! How did the move go?',
      createdAt: DateTime.now().subtract(const Duration(days: 22)),
      playedAt: null,
      pcm: Uint8List(24000),
      sampleRate: 24000,
    );
    h.briefs.state = SessionOpeningState(returning: true, brief: stale);
    await h.prep.refresh();

    final entering = h.journal.enterNotebook(_notebookId);
    await h.waitForSocket(1);
    h.socket.serverSends({'setupComplete': <String, dynamic>{}});
    expect((await entering).succeeded, isTrue);

    final context = _contextTexts(h.socket).single as String;
    expect(context,
        startsWith('[opening said] "${_bundledText('lumen_returning')}"\n'));
    expect(context, isNot(contains('[session brief]')));
    expect(context, isNot(contains('Lisbon')));
    await Future<void>.delayed(Duration.zero);
    expect(h.briefs.played, isEmpty);
  });

  test('a continuing notebook plays no opening, even with a usable brief',
      () async {
    h = _Harness(
      state: JournalState.empty().copyWith(entries: [_entry('I met Maya.')]),
    );
    h.briefs.state = SessionOpeningState(returning: true, brief: _brief());
    await h.prep.refresh();
    await h.journal.enterNotebook(_notebookId);

    expect((await h.startLive()).succeeded, isTrue);

    final context = _contextTexts(h.socket);
    expect(context.first, startsWith('[graph summary] '));
    expect(context.first, isNot(contains('[opening said]')));
    expect(context.first, isNot(contains('[session brief]')));
    await Future<void>.delayed(Duration.zero);
    expect(h.briefs.played, isEmpty);
    expect(h.prep.current!.brief!.playedAt, isNull);
  });

  test('a notebook that never went live is left without a card', () async {
    h = _Harness(
      state: JournalState.empty().copyWith(entries: [_entry('Earlier.')]),
    );
    await h.journal.enterNotebook(_notebookId);

    final left = await h.journal.leaveNotebook();

    expect(left.succeeded, isTrue);
    expect(h.cards.closed, isEmpty);
  });

  test('get_questions answers from the graph as it is now', () async {
    final now = DateTime.now();
    h = _Harness(
      state: JournalState.empty().copyWith(entities: {
        'swimming': Entity(
          id: 'swimming',
          name: 'swimming',
          type: EntityType.activity,
          metadata: const {},
          mentions: 1,
          firstSeen: now,
          lastSeen: now,
          questions: const ['What does the water give you?'],
        ),
      }),
      history: const [
        ConversationTurn(
          turnId: 'saved-1',
          role: Speaker.user,
          text: 'I swam.',
          createdAt: '2026-12-24T12:00:00.000Z',
        ),
      ],
    );
    await h.journal.enterNotebook(_notebookId);
    await h.startLive();
    h.socket.serverSends({
      'toolCall': {
        'functionCalls': [
          {'id': 'q1', 'name': 'get_questions', 'args': <String, dynamic>{}},
        ],
      },
    });
    await pumpEventQueue();
    final answer = h.socket.sent.lastWhere((m) => m['tool_response'] != null);
    expect(answer.toString(), contains('What does the water give you?'));
  });

  test('an old notebook opens quietly with its saved conversation', () async {
    h = _Harness(history: const [
      ConversationTurn(
        turnId: 'saved-1',
        role: Speaker.user,
        text: 'I met Maya.',
        createdAt: '2026-09-20T12:00:00.000Z',
      ),
      ConversationTurn(
        turnId: 'saved-2',
        role: Speaker.assistant,
        text: 'How did it go?',
        createdAt: '2026-09-20T12:00:05.000Z',
      ),
    ]);

    final entered = await h.journal.enterNotebook(_notebookId);

    expect(entered.succeeded, isTrue);
    expect(h.journal.status, SessionStatus.idle, reason: 'nothing auto-starts');
    expect(h.journal.joining, JoiningPhase.none);
    expect(h.sockets, isEmpty);
    expect(
      [for (final row in h.journal.transcriptRows) row.turn.text],
      ['I met Maya.', 'How did it go?'],
    );

    await h.startLive();
    final context = h.socket.sent[1]['client_content'] as Map;
    final turns = [
      for (final turn in context['turns'] as List)
        (
          (turn as Map)['role'],
          ((turn['parts'] as List).single as Map)['text']
        ),
    ];
    expect(
        turns.first.$2,
        matches(RegExp(r'^\[time away\] It has been about .+ since you last '
            r'talked\.\n\[graph summary\] ')),
        reason: 'how long it has been and the summary lead, then the saved '
            'conversation');
    expect(
      turns.skip(1),
      [
        ('user', 'I met Maya.'),
        ('model', 'How did it go?'),
        ('user', resumeNote),
      ],
    );
  });

  test('finalized turns from both speakers are saved once', () async {
    h = _Harness(
      state: JournalState.empty().copyWith(entries: [_entry('Earlier.')]),
    );
    await h.journal.enterNotebook(_notebookId);
    await h.startLive();

    h.socket
      ..serverSends({
        'serverContent': {
          'inputTranscription': {
            'text': 'I finished the Atlas draft.',
            'finished': true
          },
        },
      })
      ..serverSends({
        'serverContent': {
          'outputTranscription': {
            'text': 'How does it feel?',
            'finished': true
          },
        },
      })
      ..serverSends({
        'serverContent': {'turnComplete': true},
      });
    for (var i = 0; i < 50 && h.transcripts.saved.length < 2; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }

    expect(
      [for (final turn in h.transcripts.saved) (turn.role, turn.text)],
      [
        (Speaker.user, 'I finished the Atlas draft.'),
        (Speaker.assistant, 'How does it feel?'),
      ],
    );
    // Later changes don't save them again.
    h.journal.toggleMute();
    h.socket.serverSends({
      'serverContent': {'turnComplete': true}
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(h.transcripts.saved, hasLength(2));
  });

  test(
      'saved turns draft the card; leaving stops drafting before the final card',
      () async {
    final notebooks = _EndingNotebooks();
    h = _Harness(
      state: JournalState.empty().copyWith(entries: [_entry('Earlier.')]),
      supabase: notebooks,
    );
    await h.journal.enterNotebook(_notebookId);
    await h.startLive();

    h.socket
      ..serverSends({
        'serverContent': {
          'inputTranscription': {
            'text': 'I finished the Atlas draft.',
            'finished': true,
          },
        },
      })
      ..serverSends({
        'serverContent': {'turnComplete': true},
      });
    for (var i = 0; i < 200 && h.commits.commits < 1; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(h.cards.drafted, [_notebookId]);

    final left = await h.journal.leaveNotebook();
    await Future<void>.delayed(Duration.zero);
    expect(left.succeeded, isTrue);
    expect(h.cards.closed, [_notebookId]);
    // Nothing drafted after leaving began, though the drain may commit.
    expect(h.cards.drafted, [_notebookId]);
  });

  test("Lumen's turns commit without a model call of their own", () async {
    h = _Harness(
      state: JournalState.empty().copyWith(entries: [_entry('Earlier.')]),
    );
    await h.journal.enterNotebook(_notebookId);
    await h.startLive();

    h.socket
      ..serverSends({
        'serverContent': {
          'inputTranscription': {
            'text': 'I finished the Atlas draft.',
            'finished': true,
          },
        },
      })
      ..serverSends({
        'serverContent': {
          'outputTranscription': {
            'text': 'How does it feel to be done?',
            'finished': true,
          },
        },
      })
      ..serverSends({
        'serverContent': {'turnComplete': true},
      });

    // Both turns commit (so the queue drained past Lumen's turn)…
    for (var i = 0; i < 200 && h.commits.commits < 2; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(h.commits.commits, 2);
    // …but only the user's words were sent to the extraction model.
    expect(h.extractor.texts, ['I finished the Atlas draft.']);
  });

  test('Lumen not joining in time offers Retry, which can then succeed',
      () async {
    h = _Harness(openingTimeout: const Duration(milliseconds: 50));

    final entering = h.journal.enterNotebook(_notebookId);
    await h.waitForSocket(1);
    // No setup ack: the attempt times out.
    await entering;
    for (var i = 0; i < 50 && h.journal.status != SessionStatus.idle; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(h.journal.joining, JoiningPhase.failed);
    expect(h.journal.status, SessionStatus.idle);
    expect(h.sockets.single.sinkImpl.closed, isTrue);

    final retrying = h.journal.retryJoining();
    await h.waitForSocket(2);
    expect(h.journal.joining, JoiningPhase.joining);
    h.socket.serverSends({'setupComplete': <String, dynamic>{}});
    expect((await retrying).succeeded, isTrue);
    expect(h.journal.joining, JoiningPhase.none);
    expect(h.journal.status, SessionStatus.live);
  });

  test('Gemini refusing the session is not blamed on the connection',
      () async {
    h = _Harness();

    final entering = h.journal.enterNotebook(_notebookId);
    await h.waitForSocket(1);
    h.socket.serverCloses(1011, 'Your prepayment credits are depleted.');
    final result = await entering;

    expect(result.succeeded, isFalse);
    expect(result.message, contains("isn't your connection"));
    expect(h.journal.joining, JoiningPhase.unavailable);

    final retrying = h.journal.retryJoining();
    await h.waitForSocket(2);
    h.socket.serverSends({'setupComplete': <String, dynamic>{}});
    expect((await retrying).succeeded, isTrue);
    expect(h.journal.joining, JoiningPhase.none);
  });

  test('a connection that drops while joining still says so', () async {
    h = _Harness();

    final entering = h.journal.enterNotebook(_notebookId);
    await h.waitForSocket(1);
    h.socket.serverCloses(1006, null);
    final result = await entering;

    expect(result.message, contains('Check your connection'));
    expect(h.journal.joining, JoiningPhase.failed);
  });

  test('"Open without voice" drops the banner and leaves the mic idle',
      () async {
    h = _Harness(openingTimeout: const Duration(milliseconds: 50));

    final entering = h.journal.enterNotebook(_notebookId);
    await h.waitForSocket(1);
    await entering;
    for (var i = 0; i < 50 && h.journal.joining != JoiningPhase.failed; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }

    await h.journal.openWithoutVoice();

    expect(h.journal.joining, JoiningPhase.none);
    expect(h.journal.status, SessionStatus.idle);
    expect(h.mic.recording, isFalse);
  });
}
