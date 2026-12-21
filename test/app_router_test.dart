import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:lumen/app.dart';
import 'package:lumen/providers/auth_provider.dart';
import 'package:lumen/services/intro_seen_store.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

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
            {bool inn = false, bool seen = false, bool notice = false}) =>
        authRedirect(
            isLoggedIn: inn,
            location: at,
            introSeen: seen,
            hasLoginNotice: notice);

    test('a new install opens the introduction',
        () => expect(go('/dashboard'), '/welcome'));
    test('once seen, signed out goes to login',
        () => expect(go('/dashboard', seen: true), '/auth/login'));
    test('a waiting notice wins over the introduction',
        () => expect(go('/dashboard', notice: true), '/auth/login'));
    test('leaving the introduction for an account screen is not bounced back',
        () {
      expect(go('/auth/start'), isNull);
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

class _FakeStore implements IntroSeenStore {
  int writes = 0;
  @override
  Future<bool> read() async => false;
  @override
  Future<void> write() async => writes++;
}
