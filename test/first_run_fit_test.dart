// Every screen of the first run on a small phone, at normal and at twice the
// text size: nothing overflows, the main button can be reached, and whatever
// can be tapped is big enough and has a name.
import 'dart:io';
import 'dart:ui' show SemanticsAction, Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:lumen/app.dart';
import 'package:lumen/crypto/lumen_crypto.dart' show FakeKeyManager;
import 'package:lumen/crypto_ui/recovery_copy.dart';
import 'package:lumen/crypto_ui/recovery_setup_controller.dart';
import 'package:lumen/crypto_ui/recovery_setup_screen.dart';
import 'package:lumen/providers/opening_prep_provider.dart';
import 'package:lumen/providers/supabase_provider.dart';
import 'package:lumen/screens/privacy/who_hears_you_screen.dart';
import 'package:lumen/screens/setup/microphone_screen.dart';
import 'package:lumen/screens/welcome/welcome_screen.dart';
import 'package:lumen/security/app_lock_provider.dart';
import 'package:lumen/services/session_brief_service.dart';
import 'package:lumen/services/supabase_service.dart';
import 'package:lumen/theme/lumen_theme.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show AuthApiException;

import 'app_lock_test.dart' show FakeAuthenticator, MemoryStore;
import 'support/fake_key_backend.dart';
import 'support/pseudonyms.dart' hide MemoryStore;
import 'support/test_sealer.dart';

/// An iPhone SE: the smallest the app supports.
const _phone = Size(375, 667);
const _statusBar = 20.0;
const _keyboard = 300.0;

/// [iOSTapTargetGuideline], passing over what is half scrolled out of sight.
/// Flutter's own rule for that compares in the wrong coordinates once the
/// scroll view starts below a status bar.
class _TapTargets extends MinimumTapTargetGuideline {
  const _TapTargets()
      : super(
          size: const Size(44, 44),
          link: 'https://developer.apple.com/design/human-interface-guidelines',
        );

  @override
  bool shouldSkipNode(SemanticsNode node) {
    if (super.shouldSkipNode(node)) return true;
    var bounds = node.rect;
    for (var at = node; at.parent != null; at = at.parent!) {
      final transform = at.transform;
      if (transform != null) {
        bounds = MatrixUtils.transformRect(transform, bounds);
      }
      final view = at.parent!;
      if (view.flagsCollection.hasImplicitScrolling &&
          (bounds.top <= view.rect.top + .001 ||
              bounds.bottom >= view.rect.bottom - .001)) {
        return true;
      }
    }
    return false;
  }
}

class _Accounts implements SupabaseService {
  Object? error;

  @override
  Future<void> signInWithEmail(String email, String password) async {
    if (error != null) throw error!;
  }

  @override
  Future<bool> signUpWithEmail(String email, String password) async {
    if (error != null) throw error!;
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// What VoiceOver calls a button but cannot press: neither guideline sees
/// these, having no action to go by.
List<String> _unpressable(WidgetTester tester) {
  final dead = <String>[];
  void visit(SemanticsNode node) {
    final data = node.getSemanticsData();
    if (!node.isMergedIntoParent &&
        data.flagsCollection.isButton &&
        data.flagsCollection.isEnabled != Tristate.isFalse &&
        !data.flagsCollection.isHidden &&
        // Held back for a moment, as while a list settles: not missing.
        !node.areUserActionsBlocked &&
        !data.hasAction(SemanticsAction.tap)) {
      dead.add(data.label);
    }
    node.visitChildren((child) {
      visit(child);
      return true;
    });
  }

  visit(tester
      .binding.renderViews.first.owner!.semanticsOwner!.rootSemanticsNode!);
  return dead;
}

/// Lights ring for ever, so time is stepped rather than settled.
Future<void> _wait(WidgetTester tester, [int seconds = 3]) async {
  for (var i = 0; i < seconds * 2; i++) {
    await tester.pump(const Duration(milliseconds: 500));
  }
}

Future<void> _mount(
  WidgetTester tester,
  Widget app, {
  required double scale,
  List<Override> overrides = const [],
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = _phone;
  tester.view.padding = const FakeViewPadding(top: _statusBar);
  tester.view.viewPadding = const FakeViewPadding(top: _statusBar);
  addTearDown(tester.view.reset);
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  await tester.pumpWidget(ProviderScope(overrides: overrides, child: app));
  await _wait(tester);
}

MaterialApp _screen(Widget home) =>
    MaterialApp(theme: LumenTheme.light(), home: home);

/// What a screen has to meet as it stands.
Future<void> _meets(WidgetTester tester, String at) async {
  expect(tester.takeException(), isNull, reason: at);
  expect(_unpressable(tester), isEmpty, reason: at);
  await expectLater(tester, meetsGuideline(const _TapTargets()), reason: at);
  await expectLater(tester, meetsGuideline(labeledTapTargetGuideline),
      reason: at);
}

/// What a screen has to meet, as it stands and scrolled to its end.
Future<void> _fits(WidgetTester tester, Finder main, String at,
    {double keyboard = 0}) async {
  Future<void> check(String where) => _meets(tester, '$at, $where');

  await check('at rest');

  expect(main, findsOneWidget, reason: at);
  await tester.ensureVisible(main);
  await _wait(tester, 1);
  final button = tester.getRect(main);
  expect(button.top, greaterThanOrEqualTo(_statusBar), reason: at);
  expect(button.bottom, lessThanOrEqualTo(_phone.height - keyboard),
      reason: '$at: the main button is out of sight');
  expect(main.hitTestable(), findsOneWidget,
      reason: '$at: the main button is covered');
  await check('at the main button');

  for (final scroll in find.byType(Scrollable).evaluate()) {
    final position =
        ((scroll as StatefulElement).state as ScrollableState).position;
    if (position.axis == Axis.vertical) {
      position.jumpTo(position.maxScrollExtent);
    }
  }
  await _wait(tester, 1);
  await check('at the end');
}

void main() {
  setUpAll(() async {
    for (final family in ['Inter', 'Fraunces']) {
      final bytes = File('assets/fonts/$family.ttf').readAsBytesSync();
      await (FontLoader(family)
            ..addFont(Future.value(ByteData.sublistView(bytes))))
          .load();
    }
  });

  /// The lock is off, as it is until someone turns it on.
  List<Override> unlocked() => [
        privacyPreferenceStoreProvider.overrideWithValue(MemoryStore()),
        lockAuthenticatorProvider.overrideWithValue(FakeAuthenticator()),
      ];

  testWidgets('scrolled, the microphone\'s light stays below the status bar',
      (tester) async {
    await _mount(tester, _screen(const MicrophoneScreen(refused: false)),
        scale: 2, overrides: unlocked());

    expect(
        find.byWidgetPredicate((w) =>
            w is CustomPaint && '${w.painter.runtimeType}' == '_LightPainter'),
        paints
          ..clipRect(
              rect: Rect.fromLTRB(0, _statusBar, _phone.width, _phone.height)));
    await tester.pumpWidget(const SizedBox());
  });

  for (final scale in [1.0, 2.0]) {
    group('at ${(scale * 100).round()}% text', () {
      testWidgets('the five welcome scenes', (tester) async {
        final semantics = tester.ensureSemantics();
        await _mount(tester,
            MaterialApp(theme: LumenTheme.light(), home: const WelcomeScreen()),
            scale: scale);
        const next = Key('welcomeNext');
        Future<void> goOn() async {
          await tester.ensureVisible(find.byKey(next));
          await tester.pump();
          await tester.tap(find.byKey(next));
          await _wait(tester);
        }

        await _fits(tester, find.byKey(next), 'opening');
        await goOn();

        // A tap says the whole thought; the button comes once it is answered.
        await tester.ensureVisible(find.byKey(const Key('talkLight')));
        await tester.pump();
        await tester.tap(find.byKey(const Key('talkLight')));
        await _wait(tester, 10);
        await _fits(tester, find.byKey(next), 'talk');
        await goOn();

        await _fits(tester, find.byKey(next), 'remember');
        await goOn();

        await _fits(tester, find.byKey(next), 'return');
        await goOn();

        await _fits(tester, find.byKey(next), 'forget');
        // Asked about a memory: Keep and Forget take the cross's place.
        final cross = find.bySemanticsLabel('Remove Maya');
        await tester.ensureVisible(cross);
        await tester.pump();
        await tester.tap(cross);
        await _wait(tester, 1);
        await _fits(tester, find.byKey(next), 'forget, asking');
        semantics.dispose();
        await tester.pumpWidget(const SizedBox());
      });

      testWidgets('who hears you', (tester) async {
        final semantics = tester.ensureSemantics();
        await _mount(
            tester,
            _screen(const WhoHearsYouScreen(
                firstTime: true, continueLabel: 'Got it')),
            scale: scale);

        await _fits(
            tester, find.byKey(const Key('privacyContinue')), 'who hears you');
        semantics.dispose();
      });

      testWidgets('the key: explanation, words and check', (tester) async {
        for (final release in [false, true]) {
          final semantics = tester.ensureSemantics();
          final keys = FakeKeyManager();
          final controller = RecoverySetupController(
            keyManager: keys,
            userId: fakeUserId,
            onComplete: (_) async {},
          );
          await _mount(
              tester,
              _screen(RecoverySetupScreen(
                  key: ValueKey(release),
                  controller: controller,
                  releaseMode: release)),
              scale: scale);

          await _fits(tester, find.byKey(const Key('explainContinue')),
              'explanation (release $release)');
          for (final question
              in RecoveryCopy.explanation(releaseMode: release).questions) {
            await tester.ensureVisible(find.text(question.question));
            await tester.pump();
            await tester.tap(find.text(question.question));
            await _wait(tester, 1);
            await _fits(tester, find.byKey(const Key('explainContinue')),
                'explanation, "${question.question}" open');
          }

          await tester.ensureVisible(find.byKey(const Key('explainContinue')));
          await tester.pump();
          await tester.tap(find.byKey(const Key('explainContinue')));
          await _wait(tester);
          // The list builds only what is near: go down to the button first,
          // checking all there is on the way.
          Future<void> downTo(Key key, String at) async {
            await _meets(tester, '$at, at the top');
            for (var i = 0; find.byKey(key).evaluate().isEmpty; i++) {
              expect(i, lessThan(40), reason: '$at: no main button');
              await tester.drag(
                  find.byType(Scrollable).first, const Offset(0, -100));
              await tester.pump(const Duration(milliseconds: 300));
              await _meets(tester, '$at, on the way down');
            }
          }

          await downTo(const Key('phraseContinue'), 'the words');
          await _fits(
              tester, find.byKey(const Key('phraseContinue')), 'the words');

          await tester.tap(find.byKey(const Key('phraseContinue')));
          await _wait(tester);
          await downTo(const Key('confirmSubmit'), 'the check');
          await _fits(
              tester, find.byKey(const Key('confirmSubmit')), 'the check');

          semantics.dispose();
          await tester.pumpWidget(const SizedBox());
          controller.dispose();
        }
      });

      testWidgets('the microphone, asked and refused', (tester) async {
        for (final refused in [false, true]) {
          final semantics = tester.ensureSemantics();
          await _mount(
              tester,
              _screen(
                  MicrophoneScreen(key: ValueKey(refused), refused: refused)),
              scale: scale,
              overrides: unlocked());

          await _fits(
              tester,
              find.text(refused ? 'Back to home' : 'Turn on the microphone'),
              'microphone (refused $refused)');
          semantics.dispose();
          await tester.pumpWidget(const SizedBox());
        }
      });

      group('the account screens', () {
        late _Accounts accounts;

        Future<void> open(WidgetTester tester, String location) async {
          accounts = _Accounts();
          final router = GoRouter(initialLocation: location, routes: appRoutes);
          addTearDown(router.dispose);
          await _mount(
              tester,
              MaterialApp.router(
                  theme: LumenTheme.light(), routerConfig: router),
              scale: scale,
              overrides: [
                supabaseServiceProvider.overrideWithValue(accounts),
                openingPrepProvider.overrideWithValue(OpeningPrep(
                  SessionBriefService(
                    baseUrl: 'http://localhost',
                    accessTokenProvider: () async => null,
                    rpc: (fn, [params]) async => null,
                    inputs: FixedInputs(),
                    sealer: TestSealer.unused(),
                    pseudonyms: testPseudonyms(),
                  ),
                )),
              ]);
        }

        Future<void> fill(WidgetTester tester, String location) async {
          await tester.enterText(
              find.widgetWithText(TextField, 'Email'), 'ada@example.com');
          await tester.enterText(
              find.widgetWithText(TextField, 'Password'), 'test-pass-1');
          if (location == '/auth/signup') {
            await tester.enterText(
                find.widgetWithText(TextField, 'Confirm password'),
                'test-pass-1');
          }
        }

        Future<void> submit(WidgetTester tester, Key button) async {
          await tester.ensureVisible(find.byKey(button));
          await tester.pump();
          await tester.tap(find.byKey(button));
          await _wait(tester);
        }

        testWidgets('start', (tester) async {
          final semantics = tester.ensureSemantics();
          await open(tester, '/auth/start');

          await _fits(
              tester, find.byKey(const Key('appleSignInButton')), 'start');
          await _fits(
              tester, find.byKey(const Key('startHaveAccount')), 'start');
          semantics.dispose();
          await tester.pumpWidget(const SizedBox());
        });

        for (final (location, button) in const [
          ('/auth/login', Key('loginSubmit')),
          ('/auth/signup', Key('signupSubmit')),
        ]) {
          testWidgets('$location: empty, keyboard up, and with an error',
              (tester) async {
            final semantics = tester.ensureSemantics();
            await open(tester, location);
            await _fits(tester, find.byKey(button), location);

            tester.view.viewInsets = const FakeViewPadding(bottom: _keyboard);
            await fill(tester, location);
            await _wait(tester, 1);
            await _fits(tester, find.byKey(button), '$location, keyboard up',
                keyboard: _keyboard);

            accounts.error = const AuthApiException(
                'That email address and password do not match an account.',
                statusCode: '400');
            await submit(tester, button);
            expect(
                find.textContaining('do not match an account'), findsOneWidget);
            await _fits(tester, find.byKey(button), '$location, an error',
                keyboard: _keyboard);
            semantics.dispose();
          });
        }

        testWidgets('/auth/signup: check your email', (tester) async {
          final semantics = tester.ensureSemantics();
          await open(tester, '/auth/signup');
          await fill(tester, '/auth/signup');
          await submit(tester, const Key('signupSubmit'));

          expect(find.text('Check your email, then sign in'), findsOneWidget);
          await _fits(tester, find.text('Sign in'), 'check your email');
          semantics.dispose();
        });
      });
    });
  }
}
