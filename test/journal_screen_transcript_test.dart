// Stitch regression: the pill's View toggle should turn the screen over to
// the transcript page (graph behind it), and back again. The toggle is one
// button whose icon names the view it switches to: article -> transcript,
// hub -> graph. Exercises the real JournalScreen (not a composed stand-in) so
// the wiring — view button -> page transition -> transcriptRowsProvider ->
// turns — is covered.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/audio/voice_engine.dart' show MicPermission;
import 'package:go_router/go_router.dart';
import 'package:lumen/logic/turn_state.dart';
import 'package:lumen/models/journal_state.dart';
import 'package:lumen/models/upsert_activity.dart';
import 'package:lumen/providers/journal_provider.dart';
import 'package:lumen/providers/privacy_screen_provider.dart';
import 'package:lumen/providers/session_provider.dart';
import 'package:lumen/screens/journal/graph_canvas.dart';
import 'package:lumen/screens/journal/journal_screen.dart';
import 'package:lumen/screens/setup/microphone_screen.dart';
import 'package:lumen/screens/journal/transcript_page.dart';
import 'package:lumen/theme/lumen_theme.dart';

import 'support/signed_in.dart';

class _SeededJournal extends JournalNotifier {
  _SeededJournal(this._log);
  final List<ConversationTurn> _log;
  @override
  List<ConversationTurn> get conversation => _log;
  @override
  JournalState build() => JournalState.empty();
}

class _LifecycleJournal extends JournalNotifier {
  final leaveCompleter = Completer<NotebookTransitionResult>();
  String? enteredNotebookId;
  bool? enteredWithAutoStart;
  int leaveCalls = 0;

  @override
  JournalState build() => JournalState.empty();

  @override
  Future<NotebookTransitionResult> enterNotebook(
    String notebookId, {
    bool autoStart = false,
    bool offTheRecord = false,
    Future<bool> Function()? beforeOpening,
  }) async {
    enteredNotebookId = notebookId;
    enteredWithAutoStart = autoStart;
    return const NotebookTransitionResult.success();
  }

  @override
  Future<NotebookTransitionResult> leaveNotebookForCard() {
    leaveCalls += 1;
    return leaveCompleter.future;
  }
}

void main() {
  testWidgets('the transcript button turns the page to the conversation',
      (tester) async {
    // Phone-portrait surface so the page sizes from a real screen, not the
    // default 800x600 test window.
    await tester.binding.setSurfaceSize(const Size(402, 874));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    const log = <ConversationTurn>[
      ConversationTurn(
        turnId: 'user-turn',
        role: Speaker.user,
        text: 'Had coffee with Maya about the Atlas launch.',
        createdAt: '2026-09-18T12:00:00Z',
      ),
      ConversationTurn(
        turnId: 'assistant-turn',
        role: Speaker.assistant,
        text: 'When did the Atlas launch slip?',
        createdAt: '2026-09-18T12:00:01Z',
      ),
    ];

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          journalProvider.overrideWith(() => _SeededJournal(log)),
        ],
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: LumenTheme.light(),
          home: const JournalScreen(),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 16));

    // A notebook opens on its transcript, with no transition to sit through.
    expect(
      find.text('Had coffee with Maya about the Atlas launch.'),
      findsOneWidget,
    );
    expect(find.text('When did the Atlas launch slip?'), findsOneWidget);
    // The button offers the graph.
    expect(find.byIcon(Icons.article_outlined), findsNothing);
    expect(find.byIcon(Icons.hub_outlined), findsOneWidget);
    // The page covers the graph fully, so the graph stops painting.
    expect(
      find.ancestor(
        of: find.byType(GraphCanvas, skipOffstage: false),
        matching: find.byWidgetPredicate(
          (w) => w is Offstage && w.offstage,
          skipOffstage: false,
        ),
      ),
      findsOneWidget,
    );

    // Hand-drive the transitions. pumpAndSettle would hang on
    // GraphCanvas's perpetual force-sim ticker, so step frames instead.
    // To the graph: the page drops away and unmounts.
    await tester.tap(find.byIcon(Icons.hub_outlined));
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(find.byType(TranscriptPage), findsNothing);
    expect(find.byIcon(Icons.article_outlined), findsOneWidget);

    // And back to the conversation.
    await tester.tap(find.byIcon(Icons.article_outlined));
    for (var i = 0; i < 45; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(
      find.text('Had coffee with Maya about the Atlas launch.'),
      findsOneWidget,
    );

    // Unmount so the GraphCanvas ticker disposes before the test ends.
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the upsert chip shows only while the graph is in view',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(402, 874));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          journalProvider.overrideWith(() => _SeededJournal(const [])),
          upsertActivityProvider.overrideWithValue(const UpsertActivity(
            id: 1,
            entityNames: ['Maya'],
            insertedEntities: 1,
            updatedEntities: 0,
            createdRelations: 0,
          )),
        ],
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: LumenTheme.light(),
          home: const JournalScreen(),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 16));

    // Transcript (the default): no chip.
    expect(find.text('On your map'), findsNothing);

    await tester.tap(find.byIcon(Icons.hub_outlined));
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(find.text('On your map'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('home waits for the live transport to close, then shows the card',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(402, 874));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final journal = _LifecycleJournal();
    final router = GoRouter(
      initialLocation: '/notebook/notebook-a?start=true',
      routes: [
        GoRoute(
          path: '/notebook/:id',
          builder: (_, state) => JournalScreen(
            notebookId: state.pathParameters['id'],
            autoStart: state.uri.queryParameters['start'] == 'true',
          ),
          routes: [
            GoRoute(
              path: 'card',
              builder: (_, state) => Scaffold(
                body: Text('Card for ${state.pathParameters['id']}'),
              ),
            ),
          ],
        ),
        GoRoute(
          path: '/dashboard',
          builder: (_, __) => const Scaffold(body: Text('Dashboard ready')),
        ),
      ],
    );
    addTearDown(router.dispose);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          journalProvider.overrideWith(() => journal),
          micPermissionProvider
              .overrideWithValue(() async => MicPermission.granted),
          ...signedInWithKeys,
        ],
        child: MaterialApp.router(
          theme: LumenTheme.light(),
          routerConfig: router,
        ),
      ),
    );
    await tester.pump();

    expect(journal.enteredNotebookId, 'notebook-a');
    expect(journal.enteredWithAutoStart, isTrue);

    await tester.tap(find.bySemanticsLabel('Your notebooks'));
    await tester.pump();

    expect(journal.leaveCalls, 1);
    expect(find.text('Card for notebook-a'), findsNothing);

    journal.leaveCompleter.complete(
      const NotebookTransitionResult.success(),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Card for notebook-a'), findsOneWidget);
    expect(find.text('Dashboard ready'), findsNothing);
  });

  // The microphone screen's way home is the home button's own leave.
  for (final leaves in [true, false]) {
    testWidgets(
        leaves
            ? 'Back to home: nothing else starts while the notebook is left, '
                'and an empty one just goes'
            : 'Back to home when the notebook cannot be left: it stays, says '
                'why, and can be left again', (tester) async {
      tester.view
        ..physicalSize = const Size(402, 874)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final journal = _LifecycleJournal();
      final router = GoRouter(
        initialLocation: '/notebook/notebook-a',
        routes: [
          GoRoute(
            path: '/notebook/:id',
            builder: (_, state) =>
                JournalScreen(notebookId: state.pathParameters['id']),
          ),
          GoRoute(
            path: '/dashboard',
            builder: (_, __) => const Scaffold(body: Text('Dashboard ready')),
          ),
        ],
      );
      addTearDown(router.dispose);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            journalProvider.overrideWith(() => journal),
            micPermissionProvider
                .overrideWithValue(() async => MicPermission.refused),
            ...signedInWithKeys,
            privacyScreenSeenProvider.overrideWith(_Seen.new),
          ],
          child: MaterialApp.router(
            theme: LumenTheme.light(),
            routerConfig: router,
          ),
        ),
      );
      // The graph ticks forever: step frames.
      Future<void> frames() async {
        for (var i = 0; i < 60; i++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
      }

      await frames();
      await tester.tap(find.bySemanticsLabel('Microphone'));
      await frames();
      await tester.ensureVisible(find.text('Back to home'));
      await tester.tap(find.text('Back to home'));
      await frames();
      expect(find.byType(MicrophoneScreen), findsNothing);
      expect(journal.leaveCalls, 1);

      await tester.tap(find.bySemanticsLabel('Your notebooks'));
      await tester.tap(find.bySemanticsLabel('Microphone'));
      await frames();
      expect(journal.leaveCalls, 1, reason: 'no second leave');
      expect(find.byType(MicrophoneScreen), findsNothing);

      journal.leaveCompleter.complete(leaves
          ? const NotebookTransitionResult.success(nothingSaved: true)
          : const NotebookTransitionResult.failure('Still saving.'));
      await frames();
      expect(
          find.text('Dashboard ready'), leaves ? findsOneWidget : findsNothing);
      expect(find.text('Nothing saved'), findsNothing);
      if (!leaves) expect(find.text('Still saving.'), findsOneWidget);
      if (!leaves) {
        await tester.tap(find.bySemanticsLabel('Your notebooks'));
        await tester.pump();
        expect(journal.leaveCalls, 2);
      }
      await tester.pumpWidget(const SizedBox());
    });
  }
}

class _Seen extends PrivacyScreenSeen {
  @override
  Future<bool> build() async => true;
}
