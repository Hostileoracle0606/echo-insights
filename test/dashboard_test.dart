// Dashboard regression: notebooks bucket into Today / This week / Earlier by
// their start date, the hero totals sum correctly, and each card shows its
// title, summary, and meta (with a "live now" badge for an open session).
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/audio/voice_engine.dart' show MicPermission;
import 'package:lumen/models/conversation_mode.dart';
import 'package:lumen/models/notebook.dart';
import 'package:go_router/go_router.dart';
import 'package:lumen/providers/journal_provider.dart';
import 'package:lumen/providers/notebooks_provider.dart';
import 'package:lumen/providers/opening_prep_provider.dart';
import 'package:lumen/providers/privacy_screen_provider.dart';
import 'package:lumen/providers/supabase_provider.dart';
import 'package:lumen/screens/dashboard/dashboard_screen.dart';
import 'package:lumen/screens/setup/microphone_screen.dart'
    show micPermissionProvider;
import 'package:lumen/security/app_lock.dart';
import 'package:lumen/security/app_lock_provider.dart';
import 'package:lumen/services/session_deletion_service.dart';
import 'package:lumen/services/supabase_service.dart';
import 'package:lumen/services/turn_journal_service.dart';
import 'package:lumen/theme/lumen_theme.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'support/signed_in.dart';

// A fake whose createNotebook() only resolves when the test tells it to
// (via [resolve]), so the test can hold the button in its "creating" state
// for as long as it needs and count exactly how many times it was invoked.
// The underlying SupabaseClient is never touched (createNotebook is fully
// overridden) — a bare instance just satisfies the constructor.
class _StallingSupabaseService extends SupabaseService {
  _StallingSupabaseService()
      : super(
          SupabaseClient(
            'https://example.supabase.co',
            'anon-key',
            // Disable the client's background token-refresh timer — it would
            // otherwise outlive the test and trip Flutter's pending-timer
            // check on teardown.
            authOptions: const AuthClientOptions(autoRefreshToken: false),
          ),
        );

  int callCount = 0;
  final _completer = Completer<Notebook?>();

  @override
  Future<Notebook?> createNotebook({
    ConversationMode mode = ConversationMode.justTalk,
    Map<String, dynamic> context = const {},
  }) {
    callCount++;
    return _completer.future;
  }

  void resolve(Notebook? notebook) {
    if (!_completer.isCompleted) _completer.complete(notebook);
  }
}

Notebook _nb(
  String id,
  String title,
  Duration ago,
  int entities, {
  bool live = false,
}) {
  final started = DateTime.now().subtract(ago);
  return Notebook(
    id: id,
    userId: 'demo',
    title: title,
    titleSource: 'ai',
    startedAt: started,
    endedAt: live ? null : started.add(const Duration(minutes: 20)),
    entityCount: entities,
    summary: null,
    createdAt: started,
    updatedAt: started,
  );
}

class _Auth implements LockAuthenticator {
  bool passes = true;
  int prompts = 0;
  @override
  Future<bool> isAvailable() async => true;
  @override
  Future<bool> authenticate(String reason) async {
    prompts += 1;
    return passes;
  }
}

class _Seen extends PrivacyScreenSeen {
  @override
  Future<bool> build() async => true;
}

void main() {
  testWidgets('a list that cannot be read can be asked for again',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(402, 874));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    var offline = true;
    await tester.pumpWidget(ProviderScope(
      overrides: [
        notebooksProvider.overrideWith((ref) => offline
            ? throw StateError('offline')
            : [_nb('2', 'Lisbon trip', const Duration(days: 2), 11)]),
      ],
      child:
          MaterialApp(theme: LumenTheme.light(), home: const DashboardScreen()),
    ));
    Future<void> frames() async {
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
    }

    await frames();
    offline = false;
    await tester.ensureVisible(find.byKey(const Key('retryNotebooks')));
    await tester.tap(find.byKey(const Key('retryNotebooks')));
    await frames();
    expect(find.text('Lisbon trip'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('groups notebooks by time and renders hero totals + cards',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(402, 874));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final notebooks = [
      _nb('1', 'Atlas launch', const Duration(minutes: 5), 8, live: true),
      _nb('2', 'Lisbon trip', const Duration(days: 2), 11),
      _nb('3', 'Old brain-dump', const Duration(days: 40), 16),
    ];

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          notebooksProvider.overrideWith((ref) => notebooks),
        ],
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: LumenTheme.light(),
          home: const DashboardScreen(),
        ),
      ),
    );
    // Drive the hero's one-shot intro (~1.3s); its amber pulse repeats forever,
    // so don't pumpAndSettle.
    for (var i = 0; i < 90; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }

    // Lumen. logotype (word + period are separate Texts) + the greeting stacked
    // one word per line (assert the first word) + summed totals + dock.
    expect(find.bySemanticsLabel('Lumen'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('Welcome')), findsOneWidget);
    expect(find.text('3 sessions · 35 entities'), findsOneWidget);
    expect(find.text('New notebook'), findsOneWidget);

    // One bucket per spread.
    expect(find.text('Today'), findsOneWidget);
    expect(find.text('This week'), findsOneWidget);
    expect(find.text('Earlier'), findsOneWidget);

    // Cards + the live badge on the open session.
    expect(find.text('Atlas launch'), findsOneWidget);
    expect(find.text('Lisbon trip'), findsOneWidget);
    expect(find.textContaining('live now'), findsOneWidget);

    // Unmount so the pulse ticker disposes before the test ends.
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('shows the empty state when there are no notebooks',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(402, 874));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          notebooksProvider.overrideWith((ref) => <Notebook>[]),
        ],
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: LumenTheme.light(),
          home: const DashboardScreen(),
        ),
      ),
    );
    for (var i = 0; i < 90; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }

    // Greeting stacked one word per line → assert the first word.
    expect(find.bySemanticsLabel(RegExp('Welcome')), findsOneWidget);
    expect(find.text('New notebook'), findsOneWidget);
    expect(find.text('Today'), findsNothing);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
      'New notebook button shows a spinner while creating and ignores '
      'a second tap', (tester) async {
    await tester.binding.setSurfaceSize(const Size(402, 874));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final fakeService = _StallingSupabaseService();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          notebooksProvider.overrideWith((ref) => <Notebook>[]),
          supabaseServiceProvider.overrideWithValue(fakeService),
          ...signedInWithKeys,
          privacyScreenSeenProvider.overrideWith(_Seen.new),
          micPermissionProvider
              .overrideWithValue(() async => MicPermission.granted),
        ],
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: LumenTheme.light(),
          home: const DashboardScreen(),
        ),
      ),
    );
    for (var i = 0; i < 90; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }

    // Idle: icon + label, no spinner.
    expect(find.text('New notebook'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);

    // Tap once: createNotebook fires and stalls (the completer isn't
    // resolved yet), so the button should flip into its creating state.
    await tester.tap(find.byKey(const Key('newNotebookButton')));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }

    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.text('New notebook'), findsNothing);
    expect(fakeService.callCount, 1);

    // Tap again while still creating: onTap is disabled, so this must not
    // fire a second createNotebook call.
    await tester.tap(find.byKey(const Key('newNotebookButton')));
    await tester.pump();
    expect(fakeService.callCount, 1);

    // Resolve with null (simulating no signed-in user / RLS failure): the
    // button should recover to idle and surface a snackbar instead of
    // silently doing nothing.
    fakeService.resolve(null);
    await tester.pump();
    await tester.pump();

    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('New notebook'), findsOneWidget);
    expect(
      find.textContaining("Couldn't create a notebook"),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Start off the record opens the new notebook off the record',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(402, 874));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final service = _StallingSupabaseService()
      ..resolve(_nb('new', 'New', Duration.zero, 0, live: true));
    final router = GoRouter(
      initialLocation: '/dashboard',
      routes: [
        GoRoute(
          path: '/dashboard',
          builder: (_, __) => const DashboardScreen(),
        ),
        GoRoute(
          path: '/notebook/:id',
          builder: (_, state) => Text(state.uri.toString()),
        ),
      ],
    );
    addTearDown(router.dispose);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          notebooksProvider.overrideWith((ref) => <Notebook>[]),
          supabaseServiceProvider.overrideWithValue(service),
          ...signedInWithKeys,
          privacyScreenSeenProvider.overrideWith(_Seen.new),
          micPermissionProvider
              .overrideWithValue(() async => MicPermission.granted),
        ],
        child: MaterialApp.router(
          theme: LumenTheme.light(),
          routerConfig: router,
        ),
      ),
    );
    for (var i = 0; i < 90; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.tap(find.byKey(const Key('newOffTheRecordButton')));
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }

    expect(
      find.text('/notebook/new?start=true&offrecord=true'),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the notebook menu deletes a session after a confirmation',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(402, 874));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final stored = [
      _nb('1', 'Lisbon trip', const Duration(days: 2), 11),
      _nb('2', 'Old brain-dump', const Duration(days: 40), 16),
    ];
    final deleted = <String>[];
    var refreshes = 0;
    final auth = _Auth();
    final router = GoRouter(
      initialLocation: '/dashboard',
      routes: [
        GoRoute(
          path: '/dashboard',
          builder: (_, __) => const DashboardScreen(),
        ),
      ],
    );
    addTearDown(router.dispose);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          // Reads what is "stored", so a refetch after the delete is real.
          notebooksProvider.overrideWith((ref) => [...stored]),
          sessionDeletionServiceProvider.overrideWithValue(
            SessionDeletionService.withRpc((fn, params) async {
              expect(fn, 'delete_notebook');
              final id = params['p_notebook_id'] as String;
              deleted.add(id);
              stored.removeWhere((n) => n.id == id);
              return {'deleted': true};
            }),
          ),
          openingPrepProvider
              .overrideWithValue(_CountingPrep(() => refreshes++)),
          lockAuthenticatorProvider.overrideWithValue(auth),
          turnJournalServiceProvider.overrideWithValue(
            TurnJournalService(
              directoryProvider: () async => Directory.systemTemp,
            ),
          ),
        ],
        child: MaterialApp.router(
          debugShowCheckedModeBanner: false,
          theme: LumenTheme.light(),
          routerConfig: router,
        ),
      ),
    );
    for (var i = 0; i < 90; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(find.text('Lisbon trip'), findsOneWidget);

    Future<void> openMenu() async {
      final button = find.byTooltip('Notebook options').first;
      await tester.ensureVisible(button);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(button);
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
    }

    // Cancel keeps it.
    await openMenu();
    await tester.tap(find.text('Delete this session'));
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(find.text('Delete this session?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(deleted, isEmpty);
    expect(auth.prompts, 0, reason: 'Cancel asks for nothing');
    expect(find.text('Lisbon trip'), findsOneWidget);

    // A failed Face ID deletes nothing.
    auth.passes = false;
    await openMenu();
    await tester.tap(find.text('Delete this session'));
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.tap(find.text('Delete'));
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(auth.prompts, 1);
    expect(deleted, isEmpty);
    expect(find.text('Lisbon trip'), findsOneWidget);
    auth.passes = true;

    // Confirm removes it from the dashboard.
    await openMenu();
    await tester.tap(find.text('Delete this session'));
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.tap(find.text('Delete'));
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }

    expect(deleted, ['1']);
    expect(refreshes, 1);
    expect(find.text('Lisbon trip'), findsNothing);
    expect(find.text('Old brain-dump'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });
}

class _CountingPrep implements OpeningPrep {
  _CountingPrep(this._onRefresh);

  final void Function() _onRefresh;

  @override
  Future<void> refresh() async => _onRefresh();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
