import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:lumen/screens/welcome/light.dart';
import 'package:lumen/screens/welcome/scene_opening.dart';
import 'package:lumen/screens/welcome/scene_remember.dart';
import 'package:lumen/screens/welcome/scene_return.dart';
import 'package:lumen/screens/welcome/welcome_screen.dart';
import 'package:lumen/services/intro_seen_store.dart';
import 'package:lumen/theme/lumen_theme.dart';

class _Store implements IntroSeenStore {
  int writes = 0;
  @override
  Future<bool> read() async => false;
  @override
  Future<void> write() async => writes++;
}

const _channel = MethodChannel('lumen/clip');
const _light = Key('introLight');
const _next = Key('welcomeNext');
const _back = Key('welcomeBack');
const _skip = Key('welcomeSkip');
const _haveAccount = Key('welcomeHaveAccount');

/// Long enough for a scene change to finish. The light's idle ring never
/// ends, so these tests step time instead of settling.
const _sceneChange = Duration(seconds: 2);

void main() {
  // The test font is far wider than the real ones: the wordmark and the
  // light's place beside it only make sense with Fraunces.
  setUpAll(() async {
    for (final family in ['Inter', 'Fraunces']) {
      final bytes = File('assets/fonts/$family.ttf').readAsBytesSync();
      await (FontLoader(family)
            ..addFont(Future.value(ByteData.sublistView(bytes))))
          .load();
    }
  });

  late _Store store;
  late IntroSeen seen;
  late List<MethodCall> clip;
  late Object? Function() playAnswer;

  /// Every page built after /welcome, with whether the marker was set by then.
  late List<(String, bool)> opened;

  setUp(() {
    store = _Store();
    seen = IntroSeen(store);
    clip = [];
    playAnswer = () => true;
    opened = [];
  });

  Future<void> mount(
    WidgetTester tester, {
    Size size = const Size(390, 844),
    bool still = false,
    double textScale = 1,
    FakeViewPadding padding = FakeViewPadding.zero,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    tester.view.padding = padding;
    tester.view.viewPadding = padding;
    addTearDown(tester.view.reset);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel,
        (call) async {
      clip.add(call);
      return call.method == 'play' ? playAnswer() : null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null));

    GoRoute account(String path) => GoRoute(
        path: path,
        redirect: (_, __) {
          opened.add((path, seen.value));
          return null;
        },
        builder: (_, __) => Text(path));
    final router = GoRouter(initialLocation: '/welcome', routes: [
      GoRoute(path: '/welcome', builder: (_, __) => const WelcomeScreen()),
      account('/auth/start'),
      account('/auth/login'),
    ]);
    addTearDown(router.dispose);
    await tester.pumpWidget(ProviderScope(
      overrides: [introSeenProvider.overrideWithValue(seen)],
      child: MaterialApp.router(
        theme: LumenTheme.light(),
        routerConfig: router,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            disableAnimations: still,
            textScaler: TextScaler.linear(textScale),
          ),
          child: child!,
        ),
      ),
    ));
  }

  int scene(WidgetTester tester) =>
      tester.widget<LightStage>(find.byType(LightStage)).scene;
  LightStageState stage(WidgetTester tester) =>
      tester.state<LightStageState>(find.byType(LightStage));
  Offset anchor(WidgetTester tester, int scene) => tester.getCenter(
      find.byWidgetPredicate((w) => w is LightAnchor && w.scene == scene));
  Matcher near(Offset o) => within(distance: 0.5, from: o);

  /// A tap on the light in the talk plays it to the end.
  Future<void> sayIt(WidgetTester tester) async {
    await tester.ensureVisible(find.byKey(const Key('talkLight')));
    await tester.tap(find.byKey(const Key('talkLight')));
    await tester.pump(const Duration(seconds: 15));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Key key) async {
    await tester.tap(find.byKey(key));
    await tester.pump();
    await tester.pump(_sceneChange);
  }

  group('opening', () {
    testWidgets('greets, and offers both ways on', (tester) async {
      final semantics = tester.ensureSemantics();
      await mount(tester);
      await tester.pump(const Duration(seconds: 3));
      expect(find.bySemanticsLabel("Hi, I'm Lumen. What's on your mind today?"),
          findsOneWidget);
      expect(find.text('Show me'), findsOneWidget);
      expect(find.text('I already have an account'), findsOneWidget);
      expect(find.text('Tap the light to hear it'), findsOneWidget);
      expect(find.bySemanticsLabel('Hear Lumen speak'), findsOneWidget);
      expect(clip, isEmpty, reason: 'sound only on a tap');
      semantics.dispose();
    });

    testWidgets('the light hangs from the baseline, as in the prototype',
        (tester) async {
      for (final size in const [Size(390, 844), Size(375, 667)]) {
        await mount(tester, size: size, still: true);
        await tester.pumpAndSettle();
        final name = tester.renderObject<RenderParagraph>(
            find.text('Lumen', findRichText: true));
        final painter =
            TextPainter(text: name.text, textDirection: TextDirection.ltr)
              ..layout();
        addTearDown(painter.dispose);
        final baseline = name.localToGlobal(Offset.zero).dy +
            painter.computeDistanceToActualBaseline(TextBaseline.alphabetic);
        final stageTop = tester.getTopLeft(find.byType(LightStage)).dy;
        final light = stage(tester).light;
        expect(light.center.dy + stageTop, closeTo(baseline + 2, 1));
        expect(light.width, 19);
      }
    });

    testWidgets('the bar is not there: nothing to go back to or skip',
        (tester) async {
      final semantics = tester.ensureSemantics();
      await mount(tester);
      await tester.pump(_sceneChange);
      expect(find.bySemanticsLabel('Back'), findsNothing);
      expect(find.byKey(_skip).hitTestable(), findsNothing);
      semantics.dispose();
    });

    testWidgets('tapping the light plays the greeting and it speaks',
        (tester) async {
      await mount(tester);
      await tester.pump(_sceneChange);
      await tester.tap(find.byKey(_light));
      await tester.pump();
      await tester.pump();
      expect(clip.single.method, 'play');
      expect(
          clip.single.arguments, {'asset': 'assets/audio/lumen_opening.wav'});
      LightAnchor a() => tester.widget(find.byType(LightAnchor));
      expect(a().speaking, isTrue);
      await tester.pump(const Duration(milliseconds: 3600));
      expect(a().speaking, isFalse);
    });

    testWidgets('a clip that will not play changes nothing', (tester) async {
      for (final fail in <Object? Function()>[
        () => false,
        () => throw PlatformException(code: 'x'),
      ]) {
        playAnswer = fail;
        await mount(tester);
        await tester.pump(const Duration(seconds: 3));
        await tester.tap(find.byKey(_light));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 600));
        expect(tester.widget<LightAnchor>(find.byType(LightAnchor)).speaking,
            isFalse);
        expect(find.text('Tap the light to hear it').hitTestable(),
            findsOneWidget);
        expect(scene(tester), 0);
      }
    });

    testWidgets('leaving, and the app going inactive, stop the clip',
        (tester) async {
      await mount(tester);
      await tester.pump(_sceneChange);
      await tester.tap(find.byKey(_light));
      await tester.pump();
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(clip.map((c) => c.method), ['play', 'stop']);
      expect(tester.widget<LightAnchor>(find.byType(LightAnchor)).speaking,
          isFalse);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.tap(find.byKey(_light));
      await tester.pump();
      clip.clear();
      await tester.tap(find.byKey(_next));
      await tester.pump();
      expect(clip.map((c) => c.method), contains('stop'));
      await tester.pump(_sceneChange);
    });
  });

  group('moving through', () {
    testWidgets('Show me goes on, back returns', (tester) async {
      await mount(tester);
      await tester.pump(_sceneChange);
      await tap(tester, _next);
      expect(scene(tester), 1);
      await tap(tester, _back);
      expect(scene(tester), 0);
      expect(find.text('Show me'), findsOneWidget);
    });

    testWidgets('Show me tapped twice moves one scene', (tester) async {
      await mount(tester);
      await tester.pump(_sceneChange);
      await tester.tap(find.byKey(_next));
      await tester.tap(find.byKey(_next));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      await tester.tapAt(const Offset(195, 760)); // where the button was
      await tester.pump(_sceneChange);
      expect(scene(tester), 1);
    });

    testWidgets('back and forth mid-change leaves one scene', (tester) async {
      await mount(tester);
      await tester.pump(_sceneChange);
      await tester.tap(find.byKey(_next));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      await tester.binding.handlePopRoute();
      await tester.pump();
      await tester.pump(_sceneChange);
      expect(tester.takeException(), isNull);
      expect(scene(tester), 0);
      expect(find.byType(LightAnchor), findsOneWidget);
    });

    testWidgets('the last scene is Forget, and Make it mine goes to sign-up',
        (tester) async {
      await mount(tester, still: true);
      await tester.pumpAndSettle();
      for (var i = 0; i < 4; i++) {
        if (i == 1) await sayIt(tester);
        await tester.ensureVisible(find.byKey(_next));
        await tester.tap(find.byKey(_next));
        await tester.pumpAndSettle();
      }
      expect(scene(tester), 4);
      expect(find.text('It lets go\nwhen you ask.'), findsOneWidget);
      expect(find.text('Make it mine'), findsOneWidget);
      expect(opened, isEmpty);
      await tester.ensureVisible(find.byKey(_next));
      await tester.tap(find.byKey(_next));
      await tester.pumpAndSettle();
      expect(opened, [('/auth/start', true)]);
      expect(store.writes, 1);
    });

    testWidgets('the system back gesture returns to the scene before',
        (tester) async {
      await mount(tester);
      await tester.pump(_sceneChange);
      await tap(tester, _next);
      await tester.binding.handlePopRoute();
      await tester.pump();
      await tester.pump(_sceneChange);
      expect(scene(tester), 0);
      expect(opened, isEmpty);
    });

    testWidgets('a swipe from the left edge goes back', (tester) async {
      await mount(tester);
      await tester.pump(_sceneChange);
      await tap(tester, _next);
      await tester.flingFrom(const Offset(4, 400), const Offset(200, 0), 900);
      await tester.pump(_sceneChange);
      expect(scene(tester), 0);
    });

    testWidgets('Skip twice in one frame: marked, then one navigation',
        (tester) async {
      await mount(tester);
      await tester.pump(_sceneChange);
      await tap(tester, _next);
      await tester.tap(find.byKey(_skip));
      await tester.tap(find.byKey(_skip));
      await tester.pump();
      await tester.pump(_sceneChange);
      expect(opened, [('/auth/start', true)]);
      expect(store.writes, 1);
      expect(find.text('/auth/start'), findsOneWidget);
    });

    testWidgets('I already have an account marks seen and goes to login',
        (tester) async {
      await mount(tester);
      await tester.pump(_sceneChange);
      await tap(tester, _haveAccount);
      expect(opened, [('/auth/login', true)]);
      expect(store.writes, 1);
    });

    testWidgets('the last scene ends at the account', (tester) async {
      await mount(tester, still: true);
      await tester.pumpAndSettle();
      for (var i = 1; i <= 4; i++) {
        await tester.tap(find.byKey(_next));
        await tester.pumpAndSettle();
        expect(scene(tester), i);
        if (i == 1) await sayIt(tester);
      }
      await tester.tap(find.byKey(_next));
      await tester.pumpAndSettle();
      expect(opened, [('/auth/start', true)]);
    });
  });

  group('the memory scenes', () {
    testWidgets('a scene on its way out stops its ticker', (tester) async {
      await mount(tester);
      await tester.pump(_sceneChange);
      await tap(tester, _next);
      await sayIt(tester);
      await tap(tester, _next);
      expect(scene(tester), 2);
      TickerMode modeOf(Type scene) => tester.widget<TickerMode>(find
          .ancestor(of: find.byType(scene), matching: find.byType(TickerMode))
          .first);
      expect(modeOf(RememberScene).enabled, isTrue);
      await tester.tap(find.byKey(_next));
      await tester.pump(const Duration(milliseconds: 60));
      expect(scene(tester), 3);
      // Still fading out, no longer ticking; the new one is.
      expect(modeOf(RememberScene).enabled, isFalse);
      expect(modeOf(ReturnScene).enabled, isTrue);
      await tester.pump(_sceneChange);
      expect(find.byType(RememberScene), findsNothing);
    });
  });

  group('the talk', () {
    testWidgets('going back to it starts over', (tester) async {
      await mount(tester, still: true);
      await tester.tap(find.byKey(_next));
      await tester.pumpAndSettle();
      await sayIt(tester);
      expect(find.text('Mostly. What\'s the other part?'), findsOneWidget);
      await tester.tap(find.byKey(_next));
      await tester.pumpAndSettle();
      expect(scene(tester), 2);
      await tester.tap(find.byKey(_back));
      await tester.pumpAndSettle();
      expect(scene(tester), 1);
      expect(find.text('Mostly. What\'s the other part?'), findsNothing);
      expect(find.text('Hold to talk'), findsOneWidget);
      expect(find.text('Someone I love is moving away'), findsOneWidget);
    });
  });

  group('the light', () {
    testWidgets('glides to the next anchor, easing out', (tester) async {
      await mount(tester);
      await tester.pump();
      await tester.pump(_sceneChange);
      final from = anchor(tester, 0);
      expect(stage(tester).light.center, near(from));
      expect(stage(tester).light.width, 19);

      await tester.tap(find.byKey(_next));
      await tester.pump();
      expect(stage(tester).light.center, near(from), reason: 'no jump');
      await tester.pump(); // the glide's first tick
      await tester.pump(const Duration(milliseconds: 200));
      final mid = stage(tester).light.center;
      expect((mid - from).distance, greaterThan(5));
      expect((mid - anchor(tester, 1)).distance, greaterThan(1));
      await tester.pump(_sceneChange);
      expect(stage(tester).light.center, near(anchor(tester, 1)));
      expect(stage(tester).light.width, 68);
    });

    testWidgets('under reduced motion it is there after one pump',
        (tester) async {
      await mount(tester, still: true);
      expect(stage(tester).light.center, near(anchor(tester, 0)));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(_next));
      await tester.pump();
      expect(stage(tester).light.center, near(anchor(tester, 1)));
      expect(stage(tester).light.width, 68);
      await tester.pumpAndSettle(); // nothing loops
    });

    testWidgets('follows its anchor exactly, and rests without a ticker',
        (tester) async {
      final x = ValueNotifier(20.0);
      addTearDown(x.dispose);
      await tester.pumpWidget(MaterialApp(
        theme: LumenTheme.light(),
        home: LightStage(
          scene: 3,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onPanUpdate: (d) => x.value += d.delta.dx,
            child: ValueListenableBuilder(
              valueListenable: x,
              builder: (_, v, __) => Stack(children: [
                Positioned(
                  left: v,
                  top: 100,
                  child: const LightAnchor(
                      scene: 3, size: 38, look: LightLook.sun),
                ),
              ]),
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      final finger = await tester.startGesture(const Offset(30, 300));
      for (var i = 0; i < 5; i++) {
        await finger.moveBy(const Offset(30, 0));
        await tester.pump(const Duration(milliseconds: 16));
        expect(stage(tester).painted, anchor(tester, 3));
      }
      await finger.up();
      await tester.pumpAndSettle();
      expect(tester.binding.transientCallbackCount, 0);
    });
  });

  group('the light and a scrolled scene', () {
    const phone = Size(375, 667);
    const statusBar = 47.0;
    const barBottom = statusBar + 44;

    /// What the light's own layer puts on the screen.
    Future<ByteData> lightLayer(WidgetTester tester) async {
      final layer = tester.renderObject<RenderRepaintBoundary>(find
          .ancestor(
            of: find.byWidgetPredicate((w) =>
                w is CustomPaint &&
                '${w.painter.runtimeType}' == '_LightPainter'),
            matching: find.byType(RepaintBoundary),
          )
          .first);
      return (await tester.runAsync(() async {
        final image = await layer.toImage();
        final pixels = await image.toByteData();
        image.dispose();
        return pixels!;
      }))!;
    }

    int alpha(ByteData pixels, double x, double y) =>
        pixels.getUint8((y.round() * phone.width.round() + x.round()) * 4 + 3);

    bool paintedAbove(ByteData pixels, double y) {
      for (var i = 0; i < y * phone.width; i++) {
        if (pixels.getUint8(i * 4 + 3) != 0) return true;
      }
      return false;
    }

    Future<void> open(WidgetTester tester) async {
      await mount(tester,
          size: phone,
          textScale: 2,
          still: true,
          padding: const FakeViewPadding(top: statusBar));
      await tester.pumpAndSettle();
    }

    /// Scrolls [scene] until the light's centre is [y] down the screen.
    Future<void> scrollLightTo(
        WidgetTester tester, Type page, int scene, double y) async {
      final position = tester
          .state<ScrollableState>(find.descendant(
              of: find.byType(page), matching: find.byType(Scrollable)))
          .position;
      position.jumpTo(position.pixels + anchor(tester, scene).dy - y);
      await tester.pump();
      expect(anchor(tester, scene).dy, closeTo(y, 1),
          reason: 'the page scrolls that far');
    }

    testWidgets('it goes under the bar with its scene, not over it',
        (tester) async {
      await open(tester);
      for (final next in [_next, null, _next, _next]) {
        if (next == null) {
          await sayIt(tester);
          continue;
        }
        await tester.ensureVisible(find.byKey(next));
        await tester.pump();
        await tap(tester, next);
      }
      expect(scene(tester), 3);

      // The sun half over the edge: what is above it is cut off.
      await scrollLightTo(tester, ReturnScene, 3, barBottom);
      final half = await lightLayer(tester);
      final x = anchor(tester, 3).dx;
      expect(alpha(half, x, barBottom + 5), isNot(0));
      expect(paintedAbove(half, barBottom), isFalse);

      await scrollLightTo(tester, ReturnScene, 3, 30);
      expect(paintedAbove(await lightLayer(tester), barBottom), isFalse);
    });

    testWidgets('the opening has no bar: it is cut off at the status bar',
        (tester) async {
      await open(tester);

      await scrollLightTo(tester, OpeningScene, 0, statusBar);

      final pixels = await lightLayer(tester);
      expect(alpha(pixels, anchor(tester, 0).dx, statusBar + 5), isNot(0));
      expect(paintedAbove(pixels, statusBar), isFalse);
    });
  });

  group('fits', () {
    for (final (name, size, scale) in [
      ('a small phone', const Size(375, 667), 1.0),
      ('a small phone at 200% text', const Size(375, 667), 2.0),
      ('a tall phone at 200% text', const Size(390, 844), 2.0),
    ]) {
      testWidgets(name, (tester) async {
        await mount(tester, size: size, still: true, textScale: scale);
        await tester.pumpAndSettle();
        for (var i = 0; i <= 4; i++) {
          expect(tester.takeException(), isNull);
          await tester.ensureVisible(find.byKey(_next));
          await tester.pumpAndSettle();
          expect(stage(tester).light.center, near(anchor(tester, i)));
          if (i == 1) await sayIt(tester);
          await tester.ensureVisible(find.byKey(_next));
          await tester.tap(find.byKey(_next));
          await tester.pumpAndSettle();
        }
        expect(opened, [('/auth/start', true)]);
      });
    }

    testWidgets('controls are at least 44 pt and labelled', (tester) async {
      final semantics = tester.ensureSemantics();
      await mount(tester,
          still: true, padding: const FakeViewPadding(top: 62, bottom: 34));
      await tester.pumpAndSettle();
      await expectLater(tester, meetsGuideline(iOSTapTargetGuideline));
      await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
      await tester.tap(find.byKey(_next));
      await tester.pumpAndSettle();
      await expectLater(tester, meetsGuideline(iOSTapTargetGuideline));
      await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
      expect(tester.getRect(find.byKey(_back)).top, greaterThanOrEqualTo(62));
      semantics.dispose();
    });
  });
}
