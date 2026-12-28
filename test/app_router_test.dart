import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:lumen/app.dart';
import 'package:lumen/audio/audio_output.dart';
import 'package:lumen/audio/pcm_player.dart';
import 'package:lumen/crypto/lumen_crypto.dart';
import 'package:lumen/providers/auth_provider.dart';
import 'package:lumen/providers/journal_provider.dart'
    show turnJournalServiceProvider;
import 'package:lumen/providers/opening_prep_provider.dart';
import 'package:lumen/providers/voice_services_provider.dart';
import 'package:lumen/providers/key_manager_provider.dart';
import 'package:lumen/providers/login_notice_provider.dart';
import 'package:lumen/providers/supabase_provider.dart';
import 'package:lumen/security/app_lock_provider.dart';
import 'package:lumen/services/intro_seen_store.dart';
import 'package:lumen/services/notebook_runtime_service.dart';
import 'package:lumen/services/turn_journal_service.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'app_lock_test.dart' show FakeAuthenticator, MemoryStore;
import 'support/fake_key_backend.dart';

User _user(String id, {Map<String, dynamic>? meta}) => User(
      id: id,
      appMetadata: const {},
      userMetadata: meta,
      aud: 'authenticated',
      createdAt: '2026-12-21T00:00:00Z',
    );

void main() {
  group('authRedirect', () {
    test('sends authenticated users from auth screens to the dashboard', () {
      expect(
        authRedirect(isLoggedIn: true, location: '/auth/login'),
        '/dashboard',
      );
      expect(
        authRedirect(isLoggedIn: true, location: '/auth/signup'),
        '/dashboard',
      );
    });

    test('sends signed-out users from protected screens to login', () {
      expect(
        authRedirect(isLoggedIn: false, location: '/dashboard'),
        '/auth/login',
      );
      expect(
        authRedirect(isLoggedIn: false, location: '/notebook/notebook-1'),
        '/auth/login',
      );
    });

    test('does not redirect users already in the correct route family', () {
      expect(
        authRedirect(isLoggedIn: true, location: '/dashboard'),
        isNull,
      );
      expect(
        authRedirect(isLoggedIn: false, location: '/auth/login'),
        isNull,
      );
    });
  });

  group('authRedirect and the introduction', () {
    String? go(String at,
            {bool inn = false,
            bool account = false,
            bool notice = false,
            bool turns = false,
            bool paid = false,
            bool recovering = false}) =>
        authRedirect(
            isLoggedIn: inn,
            location: at,
            hadAccount: account,
            hasLoginNotice: notice,
            hasFirstTurns: turns,
            hasPaid: paid,
            recovering: recovering);

    test('a new install opens the introduction',
        () => expect(go('/dashboard'), '/welcome'));
    test('after an account, signed out goes to login',
        () => expect(go('/dashboard', account: true), '/auth/login'));
    test('reopened with a first conversation waiting, or a plan paid for', () {
      expect(go('/dashboard', turns: true), '/first/card');
      expect(go('/dashboard', turns: true, paid: true), '/first/card');
      expect(go('/dashboard', paid: true), '/first/save');
    });
    test('from the link in the email, a new password comes first', () {
      expect(
          go('/dashboard', inn: true, recovering: true), '/auth/new-password');
      expect(go('/auth/new-password', inn: true, recovering: true), isNull);
      expect(go('/auth/new-password', inn: true), '/dashboard');
    });
    test('a waiting notice wins over the introduction',
        () => expect(go('/dashboard', notice: true), '/auth/login'));
    test('leaving the introduction for an account screen is not bounced back',
        () {
      expect(go('/auth/signup'), isNull);
      expect(go('/auth/login'), isNull);
      expect(go('/welcome'), isNull);
    });
    test('signed in never sees it',
        () => expect(go('/welcome', inn: true), '/dashboard'));
  });

  group('routerProvider', () {
    late StreamController<User?> events;
    late ProviderContainer container;

    setUp(() {
      events = StreamController<User?>();
      container = ProviderContainer(overrides: [
        authProvider.overrideWith((ref) => events.stream),
        restoredUserIdProvider.overrideWithValue(null),
        appRoutesProvider.overrideWithValue([
          for (final path in ['/dashboard', '/notebook/:id'])
            GoRoute(path: path, builder: (_, __) => Text(path)),
        ]),
      ]);
    });
    tearDown(() {
      container.dispose();
      events.close();
    });

    Future<void> mount(WidgetTester tester) =>
        tester.pumpWidget(UncontrolledProviderScope(
            container: container,
            child: Consumer(
                builder: (_, ref, __) => MaterialApp.router(
                    routerConfig: ref.watch(routerProvider)))));

    Future<void> emit(WidgetTester tester, User? u) async {
      events.add(u);
      await tester.pumpAndSettle();
    }

    testWidgets(
        'a metadata update for the same user keeps the router and '
        'its stack', (tester) async {
      await mount(tester);
      await emit(tester, _user('u1'));
      final router = container.read(routerProvider);
      expect(find.text('/dashboard'), findsOneWidget);
      unawaited(router.push('/notebook/n1'));
      await tester.pumpAndSettle();
      expect(find.text('/notebook/:id'), findsOneWidget);

      await emit(tester, _user('u1', meta: {'name': 'Ada'}));

      expect(container.read(routerProvider), same(router));
      expect(find.text('/notebook/:id'), findsOneWidget);
      router.pop();
      await tester.pumpAndSettle();
      expect(find.text('/dashboard'), findsOneWidget);
    });

    testWidgets('a different user gets a new router', (tester) async {
      await mount(tester);
      await emit(tester, _user('u1'));
      final router = container.read(routerProvider);
      await emit(tester, _user('u2'));
      expect(container.read(routerProvider), isNot(same(router)));
    });

    testWidgets('signing out gets a new router', (tester) async {
      await mount(tester);
      await emit(tester, _user('u1'));
      final router = container.read(routerProvider);
      await emit(tester, null);
      expect(container.read(routerProvider), isNot(same(router)));
    });

    testWidgets(
        'while auth loads, the restored session decides: dashboard, '
        'and its data event does not rebuild the router', (tester) async {
      container.dispose();
      container = ProviderContainer(overrides: [
        authProvider.overrideWith((ref) => events.stream),
        restoredUserIdProvider.overrideWithValue('u1'),
        introSeenProvider.overrideWithValue(IntroSeen(_FakeStore())),
        appRoutesProvider.overrideWithValue([
          for (final path in ['/dashboard', '/welcome', '/auth/login'])
            GoRoute(path: path, builder: (_, __) => Text(path)),
        ]),
      ]);
      await mount(tester);
      final router = container.read(routerProvider);
      expect(find.text('/dashboard'), findsOneWidget);

      await emit(tester, _user('u1'));

      expect(container.read(routerProvider), same(router));
      expect(find.text('/dashboard'), findsOneWidget);
    });
  });

  group('the introduction, through the real router', () {
    late StreamController<User?> events;

    setUp(() => events = StreamController<User?>());
    tearDown(() => events.close());

    final routes = [
      for (final path in ['/dashboard', '/welcome', '/auth/login'])
        GoRoute(path: path, builder: (_, __) => Text(path)),
    ];

    /// A launch: auth has not answered yet.
    Future<ProviderContainer> launch(
      WidgetTester tester, {
      required IntroProgress progress,
      String? restored,
      String? notice,
    }) async {
      final container = ProviderContainer(overrides: [
        authProvider.overrideWith((ref) => events.stream),
        restoredUserIdProvider.overrideWithValue(restored),
        introSeenProvider.overrideWithValue(IntroSeen(_FakeStore(), progress)),
        appRoutesProvider.overrideWithValue(routes),
      ]);
      addTearDown(container.dispose);
      if (notice != null) {
        container.read(loginNoticeProvider.notifier).show(notice);
      }
      await tester.pumpWidget(UncontrolledProviderScope(
          container: container,
          child: Consumer(
              builder: (_, ref, __) => MaterialApp.router(
                  routerConfig: ref.watch(routerProvider)))));
      await tester.pumpAndSettle();
      return container;
    }

    for (final (name, progress, notice, lands) in [
      ('a new install', IntroProgress.none, null, '/welcome'),
      (
        'one that has only seen it',
        IntroProgress.introduction,
        null,
        '/welcome'
      ),
      ('one that had an account', IntroProgress.account, null, '/auth/login'),
      (
        'a deletion notice waiting',
        IntroProgress.none,
        deletedNotice,
        '/auth/login'
      ),
    ]) {
      testWidgets('signed out, $name: $lands', (tester) async {
        await launch(tester, progress: progress, notice: notice);
        events.add(null);
        await tester.pumpAndSettle();
        expect(find.text(lands), findsOneWidget);
      });
    }

    testWidgets('a returning signed-in person never sees it', (tester) async {
      await launch(tester, progress: IntroProgress.none, restored: 'u1');
      expect(find.text('/dashboard'), findsOneWidget, reason: 'still loading');
      expect(find.text('/welcome'), findsNothing);

      events.add(_user('u1'));
      await tester.pumpAndSettle();
      expect(find.text('/dashboard'), findsOneWidget);
    });

    /// The app's own root, with only what reaches outside it replaced.
    Future<void> pumpApp(WidgetTester tester, _FakeStore store) async {
      await tester.pumpWidget(ProviderScope(
        overrides: [
          authProvider.overrideWith((ref) => events.stream),
          restoredUserIdProvider.overrideWithValue(null),
          introSeenProvider.overrideWithValue(IntroSeen(store)),
          appRoutesProvider.overrideWithValue(routes),
          supabaseClientProvider.overrideWithValue(FakeKeyBackend().client),
          keyManagerProvider.overrideWithValue(FakeKeyManager()),
          privacyPreferenceStoreProvider.overrideWithValue(MemoryStore()),
          lockAuthenticatorProvider.overrideWithValue(FakeAuthenticator()),
          // What a sign-in warms up: the journal never finishes, so nothing
          // that follows it runs.
          turnJournalServiceProvider.overrideWithValue(_ColdJournal()),
          openingPrepProvider.overrideWithValue(_ColdOpening()),
          audioOutputProvider.overrideWithValue(_NoAudio()),
          notebookRuntimeServiceProvider.overrideWithValue(_NoRuntime()),
        ],
        child: const LumenApp(),
      ));
      await tester.pumpAndSettle();
    }

    // An iPhone reports Reduce Motion only as this flag; screens read
    // MediaQuery.disableAnimations.
    testWidgets('Reduce Motion stills the app, also when turned on later',
        (tester) async {
      addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      await pumpApp(tester, _FakeStore());
      events.add(null);
      await tester.pumpAndSettle();
      bool still() =>
          MediaQuery.disableAnimationsOf(tester.element(find.text('/welcome')));
      expect(still(), isFalse);

      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(reduceMotion: true);
      await tester.pump();
      expect(still(), isTrue);
    });

    testWidgets(
        'the app marks a signed-in person, so signing out goes to login',
        (tester) async {
      final store = _FakeStore();
      await pumpApp(tester, store);
      events.add(null);
      await tester.pumpAndSettle();
      expect(find.text('/welcome'), findsOneWidget);
      expect(store.writes, 0);

      events.add(_user('u1'));
      await tester.pumpAndSettle();
      expect(find.text('/dashboard'), findsOneWidget);
      expect(store.writes, 1);

      events.add(null);
      await tester.pumpAndSettle();
      expect(find.text('/auth/login'), findsOneWidget);
    });
  });

  group('introSeenMarkerProvider', () {
    test('a signed-in user writes the marker, a null event does not', () async {
      final events = StreamController<User?>();
      addTearDown(events.close);
      final store = _FakeStore();
      final container = ProviderContainer(overrides: [
        authProvider.overrideWith((ref) => events.stream),
        introSeenProvider.overrideWithValue(IntroSeen(store)),
      ]);
      addTearDown(container.dispose);
      container.read(introSeenMarkerProvider);

      events.add(null);
      await Future<void>.delayed(Duration.zero);
      expect(store.writes, 0);

      events.add(_user('u1'));
      await Future<void>.delayed(Duration.zero);
      expect(store.writes, 1);
    });

    test('a user already present when it is first read is marked', () async {
      final store = _FakeStore();
      final container = ProviderContainer(overrides: [
        authProvider.overrideWith((ref) => Stream.value(_user('u1'))),
        introSeenProvider.overrideWithValue(IntroSeen(store)),
      ]);
      addTearDown(container.dispose);
      await container.read(authProvider.future);

      container.read(introSeenMarkerProvider);

      expect(store.writes, 1);
    });
  });
}

class _ColdJournal implements TurnJournalService {
  @override
  Future<void> warmUp() => Completer<void>().future;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ColdOpening implements OpeningPrep {
  @override
  Future<void> refresh() async {}
  @override
  void clear() {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _NoRuntime implements NotebookRuntimeService {
  @override
  bool get isConfigured => false;
  @override
  Future<LiveSessionOutcome> startUserLiveSession() =>
      Completer<LiveSessionOutcome>().future;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _NoAudio implements AudioOutput {
  @override
  Future<PcmPlayer?> start() async => null;
  @override
  Future<void> stop() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeStore implements IntroSeenStore {
  int writes = 0;
  IntroProgress? last;
  @override
  Future<IntroProgress> read() async => IntroProgress.none;
  @override
  Future<void> write(IntroProgress progress) async {
    writes++;
    last = progress;
  }
}
