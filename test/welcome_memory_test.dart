import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/logic/intro_stories.dart';
import 'package:lumen/screens/welcome/light.dart';
import 'package:lumen/screens/welcome/scene_remember.dart';
import 'package:lumen/screens/welcome/scene_parts.dart';
import 'package:lumen/screens/welcome/scene_return.dart';
import 'package:lumen/theme/lumen_theme.dart';

const _next = Key('welcomeNext');
const _map = Key('memoryMap');
const _fact = Key('factCard');
const _sky = Key('timeSky');
const _line = Key('openingLine');

Key _node(int i) => Key('node$i');

void main() {
  setUpAll(() async {
    for (final family in ['Inter', 'Fraunces']) {
      final bytes = File('assets/fonts/$family.ttf').readAsBytesSync();
      await (FontLoader(family)
            ..addFont(Future.value(ByteData.sublistView(bytes))))
          .load();
    }
  });

  late IntroState state;
  late int nexts;
  late List<String> haptics;

  setUp(() {
    state = IntroState();
    nexts = 0;
    haptics = [];
  });
  tearDown(() => state.dispose());

  Future<void> mount(
    WidgetTester tester,
    int scene, {
    Size size = const Size(390, 844),
    bool still = false,
    double textScale = 1,
    bool ticking = true,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'HapticFeedback.vibrate') {
        haptics.add(call.arguments as String);
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.pumpWidget(MaterialApp(
      theme: LumenTheme.light(),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          disableAnimations: still,
          textScaler: TextScaler.linear(textScale),
        ),
        child: child!,
      ),
      home: Scaffold(
        body: TickerMode(
          enabled: ticking,
          child: LightStage(
            scene: scene,
            child: scene == 2
                ? RememberScene(state: state, onNext: () => nexts++)
                : ReturnScene(state: state, onNext: () => nexts++),
          ),
        ),
      ),
    ));
    await tester.pump();
  }

  /// The node scene's time, long enough for nodes to appear and settle.
  Future<void> settle(WidgetTester tester, [int ms = 3000]) async {
    for (var left = ms; left > 0; left -= 50) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Rect mapRect(WidgetTester tester) => tester.getRect(find.byKey(_map));
  Rect nodeRect(WidgetTester tester, int i) =>
      tester.getRect(find.byKey(_node(i)));

  group('what Lumen remembers', () {
    testWidgets('four nodes show, and the first is picked', (tester) async {
      await mount(tester, 2);
      await settle(tester);
      for (var i = 0; i < 4; i++) {
        expect(find.byKey(_node(i)), findsOneWidget);
        expect(
            find.descendant(
                of: find.byKey(_node(i)),
                matching: find.text(state.story.facts[i].name)),
            findsOneWidget);
      }
      expect(
          find.descendant(of: find.byKey(_fact), matching: find.text('Maya')),
          findsOneWidget);
      expect(
          find.descendant(
              of: find.byKey(_fact),
              matching: find.text(state.story.facts[0].fact)),
          findsOneWidget);
      expect(find.text('It remembers who\nand what matters.'), findsOneWidget);
      expect(
          find.text(
              'All of this came from what you just said. Tap one, or pull it around.'),
          findsOneWidget);
      final handle = tester.ensureSemantics();
      expect(
          tester.getSemantics(find.byKey(_node(0))),
          matchesSemantics(
            isButton: true,
            isSelected: true,
            hasSelectedState: true,
            hasTapAction: true,
            label: 'Maya. ${state.story.facts[0].fact}',
          ));
      handle.dispose();
    });

    testWidgets('tapping Brooklyn shows its fact', (tester) async {
      await mount(tester, 2);
      await settle(tester);
      await tester.tap(find.byKey(_node(1)));
      await tester.pump();
      await settle(tester, 600);
      expect(
          find.descendant(
              of: find.byKey(_fact), matching: find.text('Brooklyn')),
          findsOneWidget);
      expect(
          find.descendant(
              of: find.byKey(_fact),
              matching: find.text('Where Maya is going.')),
          findsOneWidget);
      expect(
          find.descendant(of: find.byKey(_fact), matching: find.text('Maya')),
          findsNothing);
    });

    testWidgets('each node is a labelled button saying its fact',
        (tester) async {
      await mount(tester, 2);
      await settle(tester);
      final handle = tester.ensureSemantics();
      for (var i = 0; i < 4; i++) {
        final f = state.story.facts[i];
        final data = tester.getSemantics(find.byKey(_node(i)));
        expect(data.label, '${f.name}. ${state.factText(i)}');
        expect(data.flagsCollection.isButton, isTrue);
        expect(data.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
        expect(nodeRect(tester, i).height, greaterThanOrEqualTo(44));
      }
      handle.dispose();
    });

    testWidgets('dragging a node moves it, and it returns after release',
        (tester) async {
      await mount(tester, 2);
      await settle(tester);
      final before = nodeRect(tester, 0).center;
      final finger = await tester.startGesture(before);
      await finger.moveBy(const Offset(40, 0));
      await tester.pump();
      await finger.moveBy(const Offset(40, 60));
      await tester.pump();
      final dragged = nodeRect(tester, 0).center;
      expect(dragged.dx - before.dx, closeTo(80, 1));
      expect(dragged.dy - before.dy, closeTo(60, 1));
      await finger.up();
      await settle(tester, 2500);
      final after = nodeRect(tester, 0).center;
      expect((after - before).distance, lessThan(9));
    });

    testWidgets('a dragged node stays inside the map', (tester) async {
      await mount(tester, 2, size: const Size(375, 667));
      await settle(tester);
      final finger = await tester.startGesture(nodeRect(tester, 2).center);
      await finger.moveBy(const Offset(-500, 900));
      await tester.pump();
      final map = mapRect(tester);
      final node = nodeRect(tester, 2);
      expect(map.contains(node.topLeft), isTrue);
      expect(map.contains(node.bottomRight), isTrue);
      await finger.up();
      await settle(tester, 500);
    });

    for (final (size, scale) in [
      (const Size(375, 667), 1.0),
      (const Size(390, 844), 1.0),
      (const Size(375, 667), 2.0),
    ]) {
      testWidgets('nodes sit inside the map and apart at $size, text x$scale',
          (tester) async {
        await mount(tester, 2, size: size, textScale: scale);
        await settle(tester);
        expect(tester.takeException(), isNull);
        final map = mapRect(tester);
        final rects = [for (var i = 0; i < 4; i++) nodeRect(tester, i)];
        for (final r in rects) {
          expect(map.contains(r.topLeft), isTrue, reason: '$r in $map');
          expect(map.contains(r.bottomRight), isTrue, reason: '$r in $map');
        }
        for (var i = 0; i < 4; i++) {
          for (var j = i + 1; j < 4; j++) {
            expect(rects[i].overlaps(rects[j]), isFalse,
                reason: 'node $i $j: ${rects[i]} ${rects[j]}');
          }
        }
        expect(find.byKey(_next), findsOneWidget);
        expect(find.text('Then what?'), findsOneWidget);
      });
    }

    testWidgets('a drag on a node does not scroll the page', (tester) async {
      await mount(tester, 2, size: const Size(375, 667), textScale: 2);
      await settle(tester);
      final scroll = tester.state<ScrollableState>(find.byType(Scrollable));
      final before = scroll.position.pixels;
      final finger = await tester.startGesture(nodeRect(tester, 0).center);
      await finger.moveBy(const Offset(0, -150));
      await tester.pump();
      await finger.moveBy(const Offset(0, 300));
      await tester.pump();
      expect(scroll.position.pixels, before);
      await finger.up();
      await settle(tester, 500);
    });

    testWidgets('under reduced motion nothing is running and nodes sit still',
        (tester) async {
      await mount(tester, 2, still: true);
      await tester.pump(const Duration(seconds: 2));
      expect(tester.binding.transientCallbackCount, 0);
      final at = [for (var i = 0; i < 4; i++) nodeRect(tester, i)];
      await tester.pump(const Duration(seconds: 2));
      for (var i = 0; i < 4; i++) {
        expect(nodeRect(tester, i), at[i]);
      }
      // A drag still works, and the node goes home on release.
      final finger = await tester.startGesture(at[0].center);
      await finger.moveBy(const Offset(50, 50));
      await tester.pump();
      expect(nodeRect(tester, 0).center.dx - at[0].center.dx, closeTo(50, 1));
      await finger.up();
      await tester.pump();
      expect(nodeRect(tester, 0), at[0]);
      expect(tester.binding.transientCallbackCount, 0);
    });

    testWidgets('the nodes\' ticker runs only while the scene is showing',
        (tester) async {
      await mount(tester, 2);
      await settle(tester, 1000);
      expect(tester.binding.transientCallbackCount, greaterThan(0));
      await mount(tester, 2, ticking: false);
      await tester.pump(const Duration(seconds: 2));
      expect(tester.binding.transientCallbackCount, 0);
    });

    testWidgets('on a 120 Hz screen every frame moves a node springing back',
        (tester) async {
      await mount(tester, 2);
      await settle(tester);
      final home = nodeRect(tester, 0).center;
      final finger = await tester.startGesture(home);
      await finger.moveBy(const Offset(70, 40));
      await tester.pump(const Duration(milliseconds: 8));
      await finger.up();
      var last = nodeRect(tester, 0).center;
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 8));
        final now = nodeRect(tester, 0).center;
        // The first step after letting go takes up to 17 ms to come.
        if (i >= 3) expect(now, isNot(last), reason: 'frame $i');
        last = now;
      }
    });

    testWidgets('a finger that rested before lifting does not fling the node',
        (tester) async {
      await mount(tester, 2);
      await settle(tester);
      final home = nodeRect(tester, 0).center;
      final finger = await tester.startGesture(home);
      var t = 0;
      for (var i = 0; i < 6; i++) {
        t += 16;
        await finger.moveBy(const Offset(12, 8),
            timeStamp: Duration(milliseconds: t));
        await tester.pump(const Duration(milliseconds: 16));
      }
      // Rests for 200 ms, then lifts.
      await tester.pump(const Duration(milliseconds: 200));
      t += 200;
      final letGo = nodeRect(tester, 0).center;
      await finger.up(timeStamp: Duration(milliseconds: t));
      var farthest = 0.0;
      for (var i = 0; i < 90; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        final c = nodeRect(tester, 0).center;
        // Distance out from home along the way it was pulled.
        farthest = [farthest, (c - home).distance - (letGo - home).distance]
            .reduce((a, b) => a > b ? a : b);
      }
      expect(farthest, lessThan(1.0));
    });

    testWidgets('a quick flick still carries on a little', (tester) async {
      await mount(tester, 2);
      await settle(tester);
      final home = nodeRect(tester, 0).center;
      final finger = await tester.startGesture(home);
      var t = 0;
      for (var i = 0; i < 4; i++) {
        t += 16;
        await finger.moveBy(const Offset(14, 0),
            timeStamp: Duration(milliseconds: t));
        await tester.pump(const Duration(milliseconds: 16));
      }
      final letGo = nodeRect(tester, 0).center;
      await finger.up(timeStamp: Duration(milliseconds: t));
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 16));
      expect(nodeRect(tester, 0).center.dx, greaterThan(letGo.dx));
    });

    testWidgets('touching a node selects it at once; the card is never blank',
        (tester) async {
      await mount(tester, 2);
      await settle(tester);
      final handle = tester.ensureSemantics();
      final finger = await tester.startGesture(nodeRect(tester, 1).center);
      await tester.pump(); // the very next frame, no time passed
      expect(
          tester
              .getSemantics(find.byKey(_node(1)))
              .flagsCollection
              .isSelected
              .toBoolOrNull(),
          isTrue);
      expect(
          tester
              .getSemantics(find.byKey(_node(0)))
              .flagsCollection
              .isSelected
              .toBoolOrNull(),
          isFalse);
      double visible() => tester
          .widgetList<FadeTransition>(find.descendant(
              of: find.byKey(_fact), matching: find.byType(FadeTransition)))
          .map((f) => f.opacity.value)
          .reduce((a, b) => a > b ? a : b);
      expect(visible(), greaterThanOrEqualTo(.5));
      for (var ms = 0; ms < 450; ms += 30) {
        await tester.pump(const Duration(milliseconds: 30));
        expect(visible(), greaterThanOrEqualTo(.5), reason: 'at $ms ms');
      }
      await tester.pump(const Duration(milliseconds: 100));
      expect(
          find.descendant(of: find.byKey(_fact), matching: find.text('Maya')),
          findsNothing);
      expect(
          find.descendant(
              of: find.byKey(_fact), matching: find.text('Brooklyn')),
          findsOneWidget);
      await finger.up();
      handle.dispose();
    });

    testWidgets('the outgoing fact leaves the semantics tree at once',
        (tester) async {
      await mount(tester, 2);
      await settle(tester);
      final handle = tester.ensureSemantics();
      expect(tester.getSemantics(find.byKey(_fact)).label,
          contains('Moving to Brooklyn'));
      final finger = await tester.startGesture(nodeRect(tester, 1).center);
      await tester.pump(const Duration(milliseconds: 16));
      final label = tester.getSemantics(find.byKey(_fact)).label;
      expect(label, contains('Where Maya is going.'));
      expect(label, isNot(contains('Moving to Brooklyn')));
      await finger.up();
      handle.dispose();
    });

    testWidgets('the card does not jump in height when the old fact goes',
        (tester) async {
      await mount(tester, 2, size: const Size(375, 667), textScale: 2);
      await settle(tester);
      double height() => tester.getRect(find.byKey(_fact)).height;
      final before = height();
      final finger = await tester.startGesture(nodeRect(tester, 1).center);
      await tester.pump(const Duration(milliseconds: 16));
      final first = height();
      expect(first, isNot(before), reason: 'a two-line fact became one line');
      for (var ms = 0; ms < 600; ms += 20) {
        await tester.pump(const Duration(milliseconds: 20));
        expect(height(), first, reason: 'at $ms ms');
      }
      await finger.up();
    });

    testWidgets('Then what? moves on', (tester) async {
      await mount(tester, 2);
      await settle(tester, 500);
      await tester.tap(find.byKey(_next));
      expect(nexts, 1);
    });
  });

  group('how it returns', () {
    final skyBox = find.byKey(_sky);

    /// The x on the sky for a point on the arc, 0 to 1.
    double xAt(WidgetTester tester, double f) {
      final r = tester.getRect(skyBox);
      return r.left + 46 + f * (r.width - 92);
    }

    String line(WidgetTester tester) =>
        tester.widget<Text>(find.byKey(_line).last).data!;

    testWidgets('starts today, with the reply as the opening', (tester) async {
      await mount(tester, 3);
      await settle(tester, 2000);
      expect(line(tester), state.story.openings[0]);
      expect(find.text('Next time, it picks\nup the thread.'), findsOneWidget);
      expect(find.text('Drag the light forward.'), findsOneWidget);
      for (final s in introStops) {
        expect(find.text(s), findsOneWidget);
      }
      expect(find.text('And if I want it gone?'), findsOneWidget);
      // One of the design's promises, awaiting the owner's approval.
      expect(
          find.text('When you open a new conversation, Lumen can pick up where '
              'you left off. It never messages you in between.'),
          findsOneWidget);
      expect(haptics, isEmpty);
    });

    testWidgets('a drag to the middle settles on the nearest stop',
        (tester) async {
      await mount(tester, 3);
      await settle(tester, 2000);
      final y = tester.getRect(skyBox).center.dy;
      final finger = await tester.startGesture(Offset(xAt(tester, 0), y));
      // 0.45 of the way: nearest of the four stops is the third (2/3)?
      // 0.45*3 = 1.35 rounds to stop 1, tomorrow.
      await finger.moveTo(Offset(xAt(tester, .45), y));
      await tester.pump();
      expect(line(tester), state.story.openings[1]);
      await finger.up();
      await settle(tester, 2000);
      expect(line(tester), state.story.openings[1]);
      // Settled: the light sits on stop 1 (a third of the way).
      final light =
          tester.state<LightStageState>(find.byType(LightStage)).light.center;
      expect(light.dx, closeTo(xAt(tester, 1 / 3), 1));
      expect(haptics, ['HapticFeedbackType.selectionClick']);
    });

    testWidgets('the light follows the finger during a drag', (tester) async {
      await mount(tester, 3);
      await settle(tester, 2000);
      final stage = tester.state<LightStageState>(find.byType(LightStage));
      final y = tester.getRect(skyBox).center.dy;
      final finger = await tester.startGesture(Offset(xAt(tester, 0), y));
      for (final f in [.1, .27, .5, .8]) {
        await finger.moveTo(Offset(xAt(tester, f), y));
        await tester.pump();
        expect(stage.light.center.dx, closeTo(xAt(tester, f), .5));
      }
      await finger.up();
      await settle(tester, 2000);
    });

    testWidgets('on a 120 Hz screen every frame moves the light settling',
        (tester) async {
      Future<(List<double>, int)> run(int frame) async {
        await mount(tester, 3);
        await settle(tester, 1000);
        final stage = tester.state<LightStageState>(find.byType(LightStage));
        final y = tester.getRect(skyBox).center.dy;
        final target = xAt(tester, 1 / 3);
        final finger = await tester.startGesture(Offset(xAt(tester, 0), y));
        await finger.moveTo(Offset(xAt(tester, .45), y));
        await tester.pump(Duration(milliseconds: frame));
        await finger.up();
        final xs = <double>[];
        var ms = 0;
        while (ms < 3000) {
          await tester.pump(Duration(milliseconds: frame));
          ms += frame;
          xs.add(stage.light.center.dx);
          if ((xs.last - target).abs() < .5) break;
        }
        return (xs, ms);
      }

      final (fast, fastMs) = await run(8);
      // After the ticker's first frame, no frame stands still.
      for (var i = 3; i < fast.length; i++) {
        expect(fast[i], isNot(fast[i - 1]), reason: 'frame $i');
      }
      final (slow, slowMs) = await run(16);
      expect(slow, isNotEmpty);
      expect((fastMs - slowMs).abs(), lessThanOrEqualTo(40),
          reason: '8 ms frames: $fastMs ms, 16 ms frames: $slowMs ms');
    });

    testWidgets(
        'a short opening stays at the card\'s left edge, in the fade too',
        (tester) async {
      state.pick(2);
      await mount(tester, 3);
      await settle(tester, 1500);
      final labelLeft = tester.getTopLeft(find.byType(WhoLabel)).dx;
      void expectLeft(String when) {
        for (final e in tester.elementList(find.byKey(_line))) {
          expect((e.renderObject! as RenderBox).localToGlobal(Offset.zero).dx,
              labelLeft,
              reason: when);
        }
      }

      expectLeft('at rest');
      final y = tester.getRect(skyBox).center.dy;
      final finger = await tester.startGesture(Offset(xAt(tester, 0), y));
      await finger.moveTo(Offset(xAt(tester, 1), y));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byKey(_line), findsNWidgets(2), reason: 'cross-fading');
      expectLeft('during the fade');
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.byKey(_line), findsOneWidget);
      expectLeft('after');
      await finger.up();
      await settle(tester, 1000);
    });

    testWidgets('each new stop makes one selection haptic', (tester) async {
      await mount(tester, 3);
      await settle(tester, 2000);
      final y = tester.getRect(skyBox).center.dy;
      final finger = await tester.startGesture(Offset(xAt(tester, 0), y));
      for (var i = 1; i <= 20; i++) {
        await finger.moveTo(Offset(xAt(tester, i / 20), y));
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(line(tester), state.story.openings[3]);
      // Stops 1, 2 and 3, once each, though many moves happened.
      expect(haptics, List.filled(3, 'HapticFeedbackType.selectionClick'));
      await finger.up();
      await settle(tester, 2000);
      expect(haptics.length, 3, reason: 'settling adds none');
      // And back.
      final back = await tester.startGesture(Offset(xAt(tester, 1), y));
      for (var i = 19; i >= 0; i--) {
        await back.moveTo(Offset(xAt(tester, i / 20), y));
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(haptics.length, 6);
      await back.up();
      await settle(tester, 2000);
    });

    testWidgets('semantics: adjustable, reads the stop and the opening',
        (tester) async {
      await mount(tester, 3);
      await settle(tester, 2000);
      final handle = tester.ensureSemantics();
      var data = tester.getSemantics(skyBox);
      expect(data.label, 'Move through time');
      expect(data.value, 'Today. ${state.story.openings[0]}');
      final d = data.getSemanticsData();
      expect(d.hasAction(SemanticsAction.increase), isTrue);
      expect(d.hasAction(SemanticsAction.decrease), isTrue);

      tester.semantics.increase(find.semantics.byLabel('Move through time'));
      await settle(tester, 2000);
      data = tester.getSemantics(skyBox);
      expect(data.value, 'Tomorrow. ${state.story.openings[1]}');
      expect(haptics.length, 1);
      tester.semantics.decrease(find.semantics.byLabel('Move through time'));
      await settle(tester, 2000);
      expect(tester.getSemantics(skyBox).value,
          'Today. ${state.story.openings[0]}');
      // Past the ends it stays.
      tester.semantics.decrease(find.semantics.byLabel('Move through time'));
      await settle(tester, 2000);
      expect(tester.getSemantics(skyBox).value,
          'Today. ${state.story.openings[0]}');
      handle.dispose();
    });

    testWidgets('under reduced motion the light jumps and nothing runs',
        (tester) async {
      await mount(tester, 3, still: true);
      await tester.pump(const Duration(seconds: 1));
      final y = tester.getRect(skyBox).center.dy;
      final finger = await tester.startGesture(Offset(xAt(tester, 0), y));
      await finger.moveTo(Offset(xAt(tester, .9), y));
      await tester.pump();
      await finger.up();
      await tester.pump();
      final light =
          tester.state<LightStageState>(find.byType(LightStage)).light.center;
      expect(light.dx, closeTo(xAt(tester, 1), 1));
      expect(line(tester), state.story.openings[3]);
      expect(tester.binding.transientCallbackCount, 0);
    });

    testWidgets('a drag on the sky does not scroll the page', (tester) async {
      await mount(tester, 3, size: const Size(375, 667), textScale: 2);
      await settle(tester, 2000);
      await tester.ensureVisible(skyBox);
      await tester.pump();
      final scroll = tester.state<ScrollableState>(find.byType(Scrollable));
      final before = scroll.position.pixels;
      final r = tester.getRect(skyBox);
      final finger = await tester.startGesture(r.center);
      await finger.moveBy(const Offset(0, -120));
      await tester.pump();
      await finger.moveBy(const Offset(0, 200));
      await tester.pump();
      expect(scroll.position.pixels, before);
      await finger.up();
      await settle(tester, 2000);
    });

    for (final (size, scale) in [
      (const Size(375, 667), 1.0),
      (const Size(390, 844), 1.0),
      (const Size(375, 667), 2.0),
    ]) {
      testWidgets('fits at $size, text x$scale', (tester) async {
        // The longest opening, at every stop.
        state.pick(1);
        await mount(tester, 3, size: size, textScale: scale);
        await settle(tester, 2000);
        expect(tester.takeException(), isNull);
        expect(find.byKey(_next), findsOneWidget);
        if (scale == 1) {
          final scroll = tester.state<ScrollableState>(find.byType(Scrollable));
          expect(scroll.position.maxScrollExtent, 0,
              reason: 'no scrolling needed');
        }
      });
    }

    testWidgets('And if I want it gone? moves on', (tester) async {
      await mount(tester, 3);
      await settle(tester, 2000);
      await tester.tap(find.byKey(_next));
      expect(nexts, 1);
    });
  });
}
