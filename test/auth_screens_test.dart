// The account screens: the start screen after the introduction, and sign-in
// and sign-up in the same look.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:lumen/app.dart';
import 'package:lumen/providers/login_notice_provider.dart';
import 'package:lumen/providers/opening_prep_provider.dart';
import 'package:lumen/providers/supabase_provider.dart';
import 'package:lumen/logic/intro_stories.dart';
import 'package:lumen/screens/auth/start_screen.dart';
import 'package:lumen/screens/welcome/light.dart';
import 'package:lumen/services/account_auth_service.dart';
import 'package:lumen/services/session_brief_service.dart';
import 'package:lumen/services/supabase_service.dart';
import 'package:lumen/theme/lumen_colors.dart';
import 'package:lumen/theme/lumen_theme.dart';
import 'package:supabase_flutter/supabase_flutter.dart'
    show
        AuthApiException,
        AuthResponse,
        AuthRetryableFetchException,
        AuthUnknownException;

import 'support/fake_auth_gateway.dart';
import 'support/pseudonyms.dart';
import 'support/test_sealer.dart';

class _Accounts implements SupabaseService {
  bool needsConfirmation = true;
  Object? error;
  Completer<void>? gate;
  final signUps = <(String, String)>[];
  final signIns = <(String, String)>[];

  @override
  Future<void> signInWithEmail(String email, String password) async {
    signIns.add((email, password));
    await gate?.future;
    if (error != null) throw error!;
  }

  @override
  Future<bool> signUpWithEmail(String email, String password) async {
    signUps.add((email, password));
    await gate?.future;
    if (error != null) throw error!;
    return needsConfirmation;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _apple = Key('appleSignInButton');

void main() {
  setUpAll(() async {
    for (final family in ['Inter', 'Fraunces']) {
      final bytes = File('assets/fonts/$family.ttf').readAsBytesSync();
      await (FontLoader(family)
            ..addFont(Future.value(ByteData.sublistView(bytes))))
          .load();
    }
  });

  late _Accounts accounts;
  late OpeningPrep prep;
  late int appleSheets;
  late Completer<AppleCredential?> appleSheet;
  late FakeAuthGateway gateway;
  late ProviderContainer container;

  setUp(() {
    accounts = _Accounts();
    appleSheets = 0;
    appleSheet = Completer();
    gateway = FakeAuthGateway();
    prep = OpeningPrep(
      SessionBriefService(
        baseUrl: 'http://localhost',
        accessTokenProvider: () async => null,
        rpc: (fn, [params]) async => null,
        inputs: FixedInputs(),
        sealer: TestSealer.unused(),
        pseudonyms: testPseudonyms(),
      ),
    );
    container = ProviderContainer(overrides: [
      supabaseServiceProvider.overrideWithValue(accounts),
      openingPrepProvider.overrideWithValue(prep),
      accountAuthServiceProvider.overrideWithValue(AccountAuthService(
        gateway,
        appleCredential: (_) {
          appleSheets++;
          return appleSheet.future;
        },
      )),
    ]);
    addTearDown(container.dispose);
  });

  /// The app's own routes, signed out, at [location].
  Future<GoRouter> mount(
    WidgetTester tester,
    String location, {
    Size size = const Size(390, 844),
    double textScale = 1,
    bool still = false,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    final router = GoRouter(initialLocation: location, routes: appRoutes);
    addTearDown(router.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(
        theme: LumenTheme.light(),
        routerConfig: router,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(textScale),
            disableAnimations: still,
          ),
          child: child!,
        ),
      ),
    ));
    await _settle(tester);
    return router;
  }

  String at(GoRouter router) =>
      router.routerDelegate.currentConfiguration.uri.path;

  group('start', () {
    testWidgets('offers Apple, email and sign-in, and no Google',
        (tester) async {
      await mount(tester, '/auth/start');

      expect(find.byType(StartScreen), findsOneWidget);
      expect(find.bySemanticsLabel('Your turn.'), findsOneWidget);
      expect(find.text('Nothing from the introduction was saved.'),
          findsOneWidget);
      expect(find.byKey(_apple), findsOneWidget);
      expect(find.text('Use my email'), findsOneWidget);
      expect(find.text('I already have an account'), findsOneWidget);
      // Apple's button also signs returning people in.
      expect(find.text('Continue with Apple'), findsOneWidget);
      expect(find.textContaining('Google'), findsNothing);
      expect(find.text('or'), findsNothing);
      for (final target in [
        find.byKey(_apple),
        find.byKey(const Key('startUseEmail')),
        find.byKey(const Key('startHaveAccount')),
      ]) {
        expect(tester.getSize(target).height, greaterThanOrEqualTo(44));
      }
    });

    testWidgets('Use my email goes to sign-up, without the introduction line',
        (tester) async {
      final router = await mount(tester, '/auth/start');

      await tester.tap(find.text('Use my email'));
      await _settle(tester);

      expect(at(router), '/auth/signup');
      expect(find.textContaining('introduction'), findsNothing);
    });

    testWidgets('I already have an account goes to login', (tester) async {
      final router = await mount(tester, '/auth/start');

      await tester.tap(find.text('I already have an account'));
      await _settle(tester);

      expect(at(router), '/auth/login');
      expect(find.textContaining('introduction'), findsNothing);
    });

    testWidgets('Back returns to the last scene, with the story picked',
        (tester) async {
      final router = await mount(tester, '/auth/start');
      router.go('/auth/start', extra: 1);
      await _settle(tester);

      await tester.tap(find.byKey(const Key('startBack')));
      await _settle(tester);

      expect(at(router), '/welcome');
      final row = find.byKey(const Key('keepRow0'));
      expect(
          find.descendant(
              of: row, matching: find.text(introStories[1].facts[0].name)),
          findsOneWidget);
      await tester.tap(find.byKey(const Key('welcomeNext')));
      await _settle(tester);
      expect(at(router), '/auth/start');
    });

    testWidgets('two quick taps on Apple\'s button start one sign-in',
        (tester) async {
      await mount(tester, '/auth/start');

      await tester.tap(find.byKey(_apple));
      await tester.tap(find.byKey(_apple));
      await tester.pump();

      expect(appleSheets, 1);
      appleSheet.complete(null);
      await _settle(tester);
    });

    testWidgets(
        'a new Apple account is marked even if the screen is gone first',
        (tester) async {
      appleSheet = Completer(); // in the test's zone, so pump completes it
      final now = DateTime.now().toUtc();
      gateway.response =
          AuthResponse(user: fakeUser(created: now, lastSignIn: now));
      await mount(tester, '/auth/start');
      await tester.tap(find.byKey(_apple));

      await tester.pumpWidget(const SizedBox());
      appleSheet.complete(const AppleCredential(identityToken: 'token'));
      await tester.pump();

      expect(prep.knownNewAccount, isTrue);
    });

    testWidgets('the light is the full stop, resting on the baseline',
        (tester) async {
      for (final scale in [1.0, 2.0]) {
        await mount(tester, '/auth/start', textScale: scale, still: true);

        final light = tester
            .state<LightStageState>(find.byType(LightStage))
            .light
            .shift(tester.getTopLeft(find.byType(LightStage)));
        if (scale == 1) {
          final title = tester.renderObject<RenderParagraph>(find
              .descendant(
                  of: find.byKey(const Key('startTitle')),
                  matching: find.byType(RichText))
              .first);
          final words = TextPainter(
              text: TextSpan(text: 'Your turn', style: title.text.style),
              textDirection: TextDirection.ltr)
            ..layout();
          addTearDown(words.dispose);
          final baseline = title.localToGlobal(Offset.zero).dy +
              words.computeDistanceToActualBaseline(TextBaseline.alphabetic);
          expect(light.bottom, closeTo(baseline, 1));
        }
        expect(light.width, moreOrLessEquals(14 * scale));
        await tester.pumpWidget(const SizedBox());
      }
    });

    testWidgets('scrolled, the light stays below the bar with Back',
        (tester) async {
      tester.view.padding = const FakeViewPadding(top: 20);
      await mount(tester, '/auth/start',
          size: const Size(375, 667), textScale: 2, still: true);

      expect(
          find.byWidgetPredicate((w) =>
              w is CustomPaint &&
              '${w.painter.runtimeType}' == '_LightPainter'),
          paints
            ..clipRect(rect: const Rect.fromLTRB(0, 66, 375, 667))
            ..circle(color: LumenColors.light.amber));
    });

    testWidgets('under reduced motion nothing moves', (tester) async {
      await mount(tester, '/auth/start', still: true);

      expect(tester.binding.hasScheduledFrame, isFalse);
    });
  });

  group('login', () {
    testWidgets('a waiting notice still shows', (tester) async {
      container.listen(loginNoticeProvider, (_, __) {});
      container.read(loginNoticeProvider.notifier).show(deletedNotice);
      await mount(tester, '/auth/login');

      expect(find.byKey(const Key('loginNotice')), findsOneWidget);
      expect(find.text(deletedNotice), findsOneWidget);
    });

    const button = Key('loginSubmit');

    Future<void> submit(WidgetTester tester) async {
      await tester.ensureVisible(find.byKey(button));
      await tester.pump();
      await tester.tap(find.byKey(button));
      await tester.pump();
    }

    Future<void> fillAndSubmit(WidgetTester tester) async {
      await tester.enterText(
          find.widgetWithText(TextField, 'Email'), ' ada@example.com ');
      await tester.enterText(
          find.widgetWithText(TextField, 'Password'), 'test-pass-1');
      await submit(tester);
    }

    testWidgets('Sign in sends the address, trimmed, and the password',
        (tester) async {
      await mount(tester, '/auth/login');

      await fillAndSubmit(tester);
      await _settle(tester);

      expect(accounts.signIns, [('ada@example.com', 'test-pass-1')]);
      expect(find.textContaining('Bad state'), findsNothing);
    });

    testWidgets('a failed sign-in says so and can be tried again',
        (tester) async {
      accounts.error = const AuthApiException('Invalid login credentials',
          statusCode: '400', code: 'invalid_credentials');
      await mount(tester, '/auth/login');

      await fillAndSubmit(tester);
      await _settle(tester);

      expect(find.text('Invalid login credentials'), findsOneWidget);
      expect(find.textContaining('statusCode'), findsNothing);
      expect(find.text(' ada@example.com '), findsOneWidget);

      accounts.error = null;
      await submit(tester);
      await _settle(tester);

      expect(accounts.signIns, hasLength(2));
      expect(find.text('Invalid login credentials'), findsNothing);
    });

    // What is not written for a person to read never reaches them.
    for (final (what, error, shown) in <(String, Object, String)>[
      (
        'no connection',
        AuthRetryableFetchException(
            message: 'ClientException, uri=https://ref.supabase.co/auth'),
        "Couldn't reach Lumen. Check your connection and try again.",
      ),
      (
        'an answer that makes no sense',
        AuthUnknownException(
            message: 'Received an empty response with status code 500',
            originalError: 'body'),
        'Could not sign in. Try again.',
      ),
      (
        'anything else',
        StateError('token abc'),
        'Could not sign in. Try again.',
      ),
    ]) {
      testWidgets('$what: a plain message', (tester) async {
        accounts.error = error;
        await mount(tester, '/auth/login');

        await fillAndSubmit(tester);
        await _settle(tester);

        expect(find.text(shown), findsOneWidget);
        expect(find.textContaining('Exception'), findsNothing);
        expect(find.textContaining('supabase'), findsNothing);
        expect(find.textContaining('token abc'), findsNothing);
      });
    }

    testWidgets('while signing in it is busy, and nothing is sent twice',
        (tester) async {
      accounts.gate = Completer();
      await mount(tester, '/auth/login');

      await fillAndSubmit(tester);

      final spinner = find.descendant(
          of: find.byKey(button),
          matching: find.byType(CircularProgressIndicator));
      expect(spinner, findsOneWidget);

      final handle = tester.ensureSemantics();
      expect(
          tester.getSemantics(find.byKey(button)),
          matchesSemantics(
            label: 'Sign in, working',
            isButton: true,
            hasEnabledState: true,
          ));
      handle.dispose();
      await tester.tap(find.byKey(button));
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(accounts.signIns, hasLength(1));

      accounts.gate!.complete();
      await _settle(tester);
      expect(spinner, findsNothing);
    });
  });

  group('signup', () {
    Future<void> fill(WidgetTester tester) async {
      await tester.enterText(
          find.widgetWithText(TextField, 'Email'), ' ada@example.com ');
      await tester.enterText(
          find.widgetWithText(TextField, 'Password'), 'test-pass-1');
      await tester.enterText(
          find.widgetWithText(TextField, 'Confirm password'), 'test-pass-1');
    }

    Future<void> submit(WidgetTester tester) async {
      final button = find.byKey(const Key('signupSubmit'));
      await tester.ensureVisible(button);
      await tester.pump();
      await tester.tap(button);
      await tester.pump();
    }

    testWidgets('with no session back, asks to check the email',
        (tester) async {
      final router = await mount(tester, '/auth/signup');

      await fill(tester);
      await submit(tester);
      await _settle(tester);

      expect(accounts.signUps, [('ada@example.com', 'test-pass-1')]);
      expect(prep.knownNewAccount, isTrue);
      expect(find.text('Check your email, then sign in'), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      expect(find.byKey(_apple), findsNothing);

      await tester.tap(find.text('Sign in'));
      await _settle(tester);
      expect(at(router), '/auth/login');
    });

    testWidgets('with a session back, never asks to check the email',
        (tester) async {
      accounts.needsConfirmation = false;
      await mount(tester, '/auth/signup');

      await fill(tester);
      await submit(tester);
      await _settle(tester);

      expect(prep.knownNewAccount, isTrue);
      expect(find.text('Check your email, then sign in'), findsNothing);
    });

    testWidgets('an error keeps the form and what was typed', (tester) async {
      accounts.error =
          const AuthApiException('User already registered', statusCode: '422');
      await mount(tester, '/auth/signup');

      await fill(tester);
      await submit(tester);
      await _settle(tester);

      expect(find.text('User already registered'), findsOneWidget);
      expect(find.text(' ada@example.com '), findsOneWidget);
      expect(prep.knownNewAccount, isFalse);
      expect(find.text('Check your email, then sign in'), findsNothing);
    });

    testWidgets('an unexpected failure says only that it failed',
        (tester) async {
      accounts.error = StateError('token abc');
      await mount(tester, '/auth/signup');

      await fill(tester);
      await submit(tester);
      await _settle(tester);

      expect(find.text('Could not create your account. Try again.'),
          findsOneWidget);
      expect(find.textContaining('token abc'), findsNothing);
    });

    testWidgets('a sign-up already running is not sent again', (tester) async {
      accounts.gate = Completer();
      await mount(tester, '/auth/signup');

      await fill(tester);
      await submit(tester);
      await tester.tap(find.byKey(const Key('signupSubmit')));
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();

      expect(accounts.signUps, hasLength(1));
      accounts.gate!.complete();
      await _settle(tester);
    });

    testWidgets('the account is marked new even if the screen is gone first',
        (tester) async {
      accounts
        ..needsConfirmation = false
        ..gate = Completer();
      await mount(tester, '/auth/signup');
      await fill(tester);
      await submit(tester);

      // Signing in rebuilds the router, which takes this screen away.
      await tester.pumpWidget(const SizedBox());
      accounts.gate!.complete();
      await tester.pump();

      expect(prep.knownNewAccount, isTrue);
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('nothing overflows on a small phone or at twice the text size',
      (tester) async {
    for (final location in ['/auth/start', '/auth/login', '/auth/signup']) {
      for (final scale in [1.0, 2.0]) {
        await mount(tester, location,
            size: const Size(375, 667), textScale: scale);
        expect(tester.takeException(), isNull, reason: '$location x$scale');
        await tester.pumpWidget(const SizedBox());
      }
    }
  });
}

/// The light on the start screen rings for ever, so time is stepped.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 3; i++) {
    await tester.pump(const Duration(seconds: 1));
  }
}
