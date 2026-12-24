// The three starters of a first conversation: when they show (through the
// real JournalNotifier and GeminiLiveClient, with only the socket, microphone,
// speaker and token source faked) and what a tap does (through the real
// JournalScreen).
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:lumen/audio/audio_output.dart';
import 'package:lumen/audio/pcm_capture.dart';
import 'package:lumen/audio/pcm_player.dart';
import 'package:lumen/logic/opening_choice.dart';
import 'package:lumen/logic/turn_state.dart';
import 'package:lumen/models/journal_state.dart';
import 'package:lumen/models/session_brief.dart';
import 'package:lumen/providers/journal_provider.dart';
import 'package:lumen/providers/opening_prep_provider.dart';
import 'package:lumen/providers/session_provider.dart';
import 'package:lumen/providers/supabase_provider.dart';
import 'package:lumen/providers/voice_services_provider.dart';
import 'package:lumen/screens/journal/composer.dart';
import 'package:lumen/screens/journal/first_starters.dart';
import 'package:lumen/screens/journal/journal_screen.dart';
import 'package:lumen/security/app_lock.dart' show lockEnabledKey;
import 'package:lumen/security/app_lock_gate.dart';
import 'package:lumen/security/app_lock_provider.dart';
import 'package:lumen/services/gemini_live_client.dart';
import 'package:lumen/services/live_credentials.dart';
import 'package:lumen/services/notebook_commit_service.dart';
import 'package:lumen/services/notebook_runtime_service.dart';
import 'package:lumen/services/session_brief_service.dart';
import 'package:lumen/services/supabase_service.dart';
import 'package:lumen/services/transcript_store.dart';
import 'package:lumen/services/turn_journal_service.dart';
import 'package:lumen/theme/lumen_theme.dart';

import 'app_lock_test.dart' show FakeAuthenticator, MemoryStore;
import 'support/fake_live_socket.dart';

const _notebookId = '8e03b8f4-4f20-4df3-8398-d854adc32b14';

class _Mic implements MicCapture {
  bool recording = false;

  /// While set, stopping (and so the pause) has not finished.
  Completer<void>? stopping;

  @override
  Future<bool> hasPermission() async => true;
  @override
  Future<void> start(void Function(Uint8List pcm16) onChunk) async =>
      recording = true;
  @override
  Future<void> stop() async {
    await stopping?.future;
    recording = false;
  }
}

/// A speaker that works, or one that cannot start (so the greeting is over
/// as soon as it is tried).
class _Speaker implements PcmAudioBackend {
  _Speaker({required this.works});
  final bool works;

  @override
  Future<void> start() async {
    if (!works) throw StateError('no speaker');
  }

  @override
  Future<void> schedule(Uint8List pcm16, int sampleRate) async {}
  @override
  Future<void> stop() async {}
  @override
  Future<void> dispose() async {}
}

class _Commits implements NotebookCommitService {
  @override
  Future<NotebookSnapshot?> getNotebookSnapshot(String notebookId) async =>
      NotebookSnapshot(
          notebookId: notebookId, revision: 0, state: JournalState.empty());
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TurnJournal implements TurnJournalService {
  @override
  Future<void> persistTurn(FinalizedTurn turn) async {}
  @override
  Future<List<TurnJournalCheckpoint>> loadCheckpoints(String id) async =>
      const [];
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Transcripts implements TranscriptStore {
  @override
  Future<List<ConversationTurn>> load(String id, {int limit = 500}) async =>
      const [];
  @override
  Future<void> save(String id, ConversationTurn turn) async {}
}

class _Briefs implements SessionBriefService {
  SessionOpeningState? state;
  @override
  Future<SessionOpeningState> load() async => state!;
  @override
  Future<void> markPlayed(DateTime createdAt) async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Unused implements SupabaseService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Harness {
  _Harness({bool speakerWorks = false}) {
    credentials = LiveCredentials(fetch: () async {
      final now = DateTime.now();
      return LiveSessionReady(
        sessionToken: 'auth_tokens/t',
        expiresAt: now.add(const Duration(minutes: 30)),
        newSessionExpiresAt: now.add(const Duration(minutes: 10)),
        model: 'gemini-3.1-flash-live-preview',
      );
    });
    container = ProviderContainer(overrides: [
      notebookCommitServiceProvider.overrideWithValue(_Commits()),
      turnJournalServiceProvider.overrideWithValue(_TurnJournal()),
      transcriptStoreProvider.overrideWithValue(_Transcripts()),
      supabaseServiceProvider.overrideWithValue(_Unused()),
      privacyPreferenceStoreProvider.overrideWithValue(lockStore),
      lockAuthenticatorProvider.overrideWithValue(authenticator),
      lockClockProvider.overrideWithValue(() => clock),
      sessionBriefServiceProvider.overrideWithValue(briefs),
      liveCredentialsProvider.overrideWithValue(credentials),
      audioOutputProvider.overrideWithValue(AudioOutput(
        createPlayer: () => PcmPlayer(backend: _Speaker(works: speakerWorks)),
      )),
      micCaptureFactoryProvider.overrideWithValue(() => mic),
      liveClientFactoryProvider.overrideWithValue(
        ({required String sessionToken, required String model}) =>
            GeminiLiveClient(
          sessionToken: sessionToken,
          model: model,
          systemInstruction: 'system',
          voice: 'Aoede',
          tools: const [],
          channelFactory: (uri) => socket = FakeLiveSocket(uri),
        ),
      ),
    ]);
    credentials.start();
    // The screen keeps watching; so does the test.
    container.listen(firstStartersVisibleProvider, (_, __) {});
  }

  final briefs = _Briefs();
  final mic = _Mic();

  /// The app lock: off unless a test turns it on.
  final lockStore = MemoryStore();
  final authenticator = FakeAuthenticator();
  DateTime clock = DateTime(2026, 12, 21, 9);

  late final ProviderContainer container;
  late final LiveCredentials credentials;
  FakeLiveSocket? socket;

  JournalNotifier get journal => container.read(journalProvider.notifier);
  OpeningPrep get prep => container.read(openingPrepProvider);
  bool get visible => container.read(firstStartersVisibleProvider);

  /// What has reached Gemini as realtime input since [from] messages were
  /// sent, by kind, in order.
  List<String> realtimeSince(int from) => [
        for (final message in socket!.sent.skip(from))
          if (message['realtime_input'] case final Map input) input.keys.single,
      ];

  /// Opens a new notebook and plays the server's setup ack.
  Future<void> open({bool offTheRecord = false}) async {
    final entering =
        journal.enterNotebook(_notebookId, offTheRecord: offTheRecord);
    for (var i = 0; i < 200 && socket == null; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    socket!.serverSends({'setupComplete': <String, dynamic>{}});
    expect((await entering).succeeded, isTrue);
    await settle();
  }

  Future<void> settle() async {
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  void dispose() {
    credentials.stop();
    container.dispose();
  }
}

/// A live first conversation as the screen sees it, with what a tap does to it
/// written down.
class _ScreenJournal extends JournalNotifier {
  _ScreenJournal({this.accepts = true});

  final bool accepts;
  final calls = <String>[];
  SessionStatus current = SessionStatus.live;
  final said = <ConversationTurn>[];

  @override
  JournalState build() => JournalState.empty();
  @override
  SessionStatus get status => current;
  @override
  OpeningChoice? get openingChoice => OpeningChoice.intro;
  @override
  bool get openingInProgress => false;
  @override
  List<TranscriptRow> get transcriptRows =>
      [for (final turn in said) (turn: turn, pending: false)];

  void go(SessionStatus next) {
    current = next;
    state = state.copyWith();
  }

  @override
  Future<void> pauseMic() async {
    calls.add('pause');
    await null; // as the real one: the status moves after the tap
    current = SessionStatus.paused;
    state = state.copyWith();
  }

  @override
  Future<NotebookTransitionResult> resumeMic() async {
    calls.add('resume');
    await null;
    current = SessionStatus.live;
    state = state.copyWith();
    return const NotebookTransitionResult.success();
  }

  @override
  bool sendTypedTurn(String text) {
    calls.add('send $text');
    if (!accepts) return false;
    said.add(ConversationTurn(
      turnId: 'typed-1',
      role: Speaker.user,
      text: text,
      createdAt: '2026-12-21T10:00:00Z',
      startedAt: '2026-12-21T10:00:00Z',
      input: TurnInput.typed,
    ));
    state = state.copyWith();
    return true;
  }
}

/// Lets the real client and its socket run, then draws.
Future<void> _run(WidgetTester tester) async {
  for (var i = 0; i < 2; i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 500));
  }
}

/// The app behind its lock gate, as the real one is.
Widget _gated(BuildContext context, Widget? child) =>
    AppLockGate(child: child!);

/// iOS taking the app off the screen, and bringing it back.
void _toBackground(WidgetTester tester) {
  for (final state in [
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
  ]) {
    tester.binding.handleAppLifecycleStateChanged(state);
  }
}

void _toFront(WidgetTester tester) {
  for (final state in [
    AppLifecycleState.hidden,
    AppLifecycleState.inactive,
    AppLifecycleState.resumed,
  ]) {
    tester.binding.handleAppLifecycleStateChanged(state);
  }
}

/// The real JournalScreen over the real notifier and Gemini client, in a live
/// first conversation whose greeting is over.
Future<_Harness> _pumpLive(WidgetTester tester, {bool lockOn = false}) async {
  late _Harness h;
  await tester.runAsync(() async {
    h = _Harness();
    if (lockOn) h.lockStore.values[lockEnabledKey] = true;
    h.prep.markNewAccount();
    await h.open();
  });
  addTearDown(h.dispose);
  tester.view
    ..physicalSize = const Size(390, 844)
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final router = GoRouter(routes: [
    GoRoute(path: '/', builder: (_, __) => const JournalScreen()),
    GoRoute(
        path: '/dashboard',
        builder: (_, __) => const Scaffold(body: Text('home'))),
  ]);
  addTearDown(router.dispose);
  await tester.pumpWidget(UncontrolledProviderScope(
    container: h.container,
    child: MaterialApp.router(
      theme: LumenTheme.light(),
      routerConfig: router,
      builder: _gated,
    ),
  ));
  await _run(tester);
  return h;
}

Future<_ScreenJournal> _pumpScreen(
  WidgetTester tester, {
  bool accepts = true,
  Size size = const Size(390, 844),
  double textScale = 1,
  bool still = false,
  SessionStatus status = SessionStatus.live,
}) async {
  final journal = _ScreenJournal(accepts: accepts)..current = status;
  tester.view
    ..physicalSize = size
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ProviderScope(
    overrides: [
      journalProvider.overrideWith(() => journal),
      privacyPreferenceStoreProvider.overrideWithValue(MemoryStore()),
    ],
    child: MaterialApp(
      theme: LumenTheme.light(),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: TextScaler.linear(textScale),
          disableAnimations: still,
        ),
        child: _gated(context, child),
      ),
      home: const JournalScreen(),
    ),
  ));
  await tester.pump(const Duration(seconds: 1));
  return journal;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('when they show', () {
    late _Harness h;
    tearDown(() => h.dispose());

    test('a first conversation, once the greeting has been heard', () async {
      h = _Harness(speakerWorks: true);
      h.prep.markNewAccount();

      await h.open();

      expect(h.journal.openingChoice, OpeningChoice.intro);
      expect(h.journal.status, SessionStatus.live);
      expect(h.journal.openingInProgress, isTrue);
      expect(h.visible, isFalse, reason: 'Lumen still has the floor');

      for (var i = 0; i < 300 && h.journal.openingInProgress; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(h.visible, isTrue);
    });

    test('never for a returning opening, brief or fallback', () async {
      h = _Harness();
      await h.open(); // nothing known about the account: fallback
      expect(h.journal.openingChoice, OpeningChoice.fallback);
      expect(h.journal.openingInProgress, isFalse);
      expect(h.visible, isFalse);
      h.dispose();

      h = _Harness();
      h.briefs.state = SessionOpeningState(
        returning: true,
        brief: SessionBrief(
          focus: const ['Maya'],
          openingThread: 'the move',
          openingLine: 'How did the move go?',
          createdAt: DateTime.now().toUtc(),
          playedAt: null,
          pcm: Uint8List(4800),
          sampleRate: 24000,
        ),
      );
      await h.prep.refresh();
      await h.open();
      expect(h.journal.openingChoice, OpeningChoice.brief);
      expect(h.visible, isFalse);
    });

    test('gone while the person is speaking, and after', () async {
      h = _Harness();
      h.prep.markNewAccount();
      await h.open();
      expect(h.visible, isTrue);

      h.socket!.serverSends({
        'serverContent': {
          'inputTranscription': {'text': 'So today'},
        },
      });
      await h.settle();
      expect(h.journal.liveUserText, isNotEmpty);
      expect(h.visible, isFalse);

      h.socket!.serverSends({
        'serverContent': {
          'outputTranscription': {'text': 'Go on.'},
        },
      });
      h.socket!.serverSends({
        'serverContent': {'turnComplete': true},
      });
      await h.settle();
      expect(h.visible, isFalse);
    });

    test('gone after a typed turn', () async {
      h = _Harness();
      h.prep.markNewAccount();
      await h.open();

      expect(h.journal.sendTypedTurn('Something from today'), isTrue);

      expect(h.visible, isFalse, reason: 'at once, before the next frame');
    });

    test('off the record too, and gone once something is said there', () async {
      h = _Harness();
      h.prep.markNewAccount();
      await h.open(offTheRecord: true);
      expect(h.journal.offTheRecord, isTrue);
      expect(h.visible, isTrue);

      h.journal.sendTypedTurn('Something from today');

      expect(h.visible, isFalse);
    });

    test('only while the session is live', () async {
      h = _Harness();
      h.prep.markNewAccount();
      await h.open();

      await h.journal.pauseMic();
      expect(h.visible, isFalse);
      await h.journal.resumeMic();
      expect(h.visible, isTrue);
    });
  });

  group('on the journal screen', () {
    testWidgets('a tap sends that sentence once and gives the mic back',
        (tester) async {
      final journal = await _pumpScreen(tester);
      for (final starter in firstStarters) {
        expect(find.text(starter), findsOneWidget);
      }

      // Twice before the screen can redraw.
      await tester.tap(find.text("I don't know where to start"));
      await tester.tap(find.text("I don't know where to start"),
          warnIfMissed: false);
      await tester.pump(const Duration(seconds: 1));

      expect(journal.calls,
          ['pause', "send I don't know where to start", 'resume']);
      expect(journal.current, SessionStatus.live);
      expect(find.byType(FirstStarters), findsNothing);
    });

    testWidgets(
        'the sentence reaches Gemini only after the end of the audio, once, '
        'and the mic comes back', (tester) async {
      final h = await _pumpLive(tester);
      h.mic.stopping = Completer();
      final before = h.socket!.sent.length;

      // Twice before the screen can redraw.
      await tester.tap(find.text('Something from today'));
      await tester.tap(find.text('Something from today'), warnIfMissed: false);
      await _run(tester);

      expect(h.realtimeSince(before), ['audio_stream_end'],
          reason: 'the pause has not finished');

      h.mic.stopping!.complete();
      await _run(tester);

      expect(h.realtimeSince(before), ['audio_stream_end', 'text']);
      expect(h.journal.status, SessionStatus.live);
      expect(h.mic.recording, isTrue);
      expect(find.byType(FirstStarters), findsNothing);
      expect(find.textContaining('could not be sent'), findsNothing);
    });

    testWidgets('leaving before the pause has finished sends nothing',
        (tester) async {
      final h = await _pumpLive(tester);
      h.mic.stopping = Completer();
      final before = h.socket!.sent.length;
      await tester.tap(find.text('Something from today'));
      await _run(tester);

      await tester.tap(find.bySemanticsLabel('Your notebooks'));
      await tester.pump();
      h.mic.stopping!.complete();
      await _run(tester);

      expect(h.realtimeSince(before), isNot(contains('text')));
      expect(find.textContaining('could not be sent'), findsNothing);
    });

    testWidgets(
        'the app left before the pause has finished: nothing is sent, and the '
        'mic stays paused', (tester) async {
      final h = await _pumpLive(tester);
      h.mic.stopping = Completer();
      final before = h.socket!.sent.length;
      await tester.tap(find.text('Something from today'));
      await _run(tester);

      _toBackground(tester);
      await _run(tester);
      h.mic.stopping!.complete();
      await _run(tester);

      expect(h.realtimeSince(before), ['audio_stream_end']);
      expect(h.mic.recording, isFalse);
      expect(h.journal.status, SessionStatus.paused);

      _toFront(tester);
      await _run(tester);
      expect(h.realtimeSince(before), ['audio_stream_end']);
      expect(h.mic.recording, isFalse);
    });

    testWidgets(
        'back to a shut app lock before the pause has finished: nothing is '
        'sent, and the mic stays paused', (tester) async {
      final h = await _pumpLive(tester, lockOn: true);
      h.mic.stopping = Completer();
      final before = h.socket!.sent.length;
      await tester.tap(find.text('Something from today'));
      await _run(tester);

      // Away past the grace period, and Face ID cancelled.
      h.authenticator.passes = false;
      _toBackground(tester);
      h.clock = h.clock.add(const Duration(minutes: 10));
      _toFront(tester);
      await _run(tester);
      expect(find.byKey(const Key('lockScreen')), findsOneWidget);
      h.mic.stopping!.complete();
      await _run(tester);

      expect(h.realtimeSince(before), ['audio_stream_end']);
      expect(h.mic.recording, isFalse);
      expect(h.journal.status, SessionStatus.paused);
    });

    testWidgets(
        'Type before the pause has finished: the sentence is sent, and the mic '
        'stays paused until the composer closes', (tester) async {
      final h = await _pumpLive(tester);
      h.mic.stopping = Completer();
      final before = h.socket!.sent.length;
      await tester.tap(find.text('Something from today'));
      await _run(tester);

      await tester.tap(find.bySemanticsLabel('Type instead'));
      await _run(tester);
      h.mic.stopping!.complete();
      await _run(tester);

      expect(h.realtimeSince(before), ['audio_stream_end', 'text']);
      expect(find.byType(Composer), findsOneWidget);
      expect(h.mic.recording, isFalse);
      expect(h.journal.status, SessionStatus.paused);

      await tester.tap(find.bySemanticsLabel('Switch to voice'));
      await _run(tester);
      expect(h.mic.recording, isTrue);
      expect(h.journal.status, SessionStatus.live);
    });

    testWidgets('under reduced motion they are there at once', (tester) async {
      final journal =
          await _pumpScreen(tester, still: true, status: SessionStatus.paused);
      expect(find.byType(FirstStarters), findsNothing);

      journal.go(SessionStatus.live);
      await tester.pump();

      final starters = find.byType(FirstStarters);
      final atOnce = tester.getRect(starters);
      final faded = tester
          .widgetList<Opacity>(
              find.ancestor(of: starters, matching: find.byType(Opacity)))
          .where((o) => o.opacity < 1);
      expect(faded, isEmpty);
      await tester.pump(const Duration(seconds: 1));
      expect(tester.getRect(starters), atOnce);
    });

    testWidgets('a sentence that cannot be sent leaves them there',
        (tester) async {
      final journal = await _pumpScreen(tester, accepts: false);

      await tester.tap(find.text('Something from today'));
      await tester.pump(const Duration(seconds: 1));

      expect(journal.calls, ['pause', 'send Something from today', 'resume']);
      expect(journal.current, SessionStatus.live);
      expect(find.byType(FirstStarters), findsOneWidget);
      expect(find.text('That could not be sent. Try again.'), findsOneWidget);
    });

    testWidgets('each is a button with a 44 pt target', (tester) async {
      await _pumpScreen(tester);
      for (final starter in firstStarters) {
        expect(
          tester.getSemantics(find.text(starter)),
          isSemantics(label: starter, isButton: true, hasTapAction: true),
        );
        final target = find.ancestor(
            of: find.text(starter), matching: find.byType(GestureDetector));
        expect(tester.getSize(target.first).height, greaterThanOrEqualTo(44));
      }
    });

    testWidgets('all reachable on a small phone at 200% text', (tester) async {
      final errors = <FlutterErrorDetails>[];
      final report = FlutterError.onError;
      // Put back even if the screen throws on the way up.
      addTearDown(() => FlutterError.onError = report);
      FlutterError.onError = errors.add;
      await _pumpScreen(tester, size: const Size(375, 667), textScale: 2);
      FlutterError.onError = report;

      // The test font is wider than Inter: it alone overflows the top bar's row.
      expect(
        errors.where((e) => !e.toString().contains('journal_top_bar.dart')),
        isEmpty,
      );
      for (final starter in firstStarters) {
        expect(find.text(starter).hitTestable(), findsOneWidget);
      }
    });
  });
}
