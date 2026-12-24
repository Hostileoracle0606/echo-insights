import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/logic/intro_stories.dart';
import 'package:lumen/screens/welcome/light.dart';
import 'package:lumen/screens/welcome/scene_talk.dart';
import 'package:lumen/theme/lumen_theme.dart';

const _light = Key('talkLight');
const _next = Key('welcomeNext');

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
    WidgetTester tester, {
    Size size = const Size(390, 844),
    bool still = false,
    double textScale = 1,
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
        body: LightStage(
          scene: 1,
          child: TalkScene(state: state, onNext: () => nexts++),
        ),
      ),
    ));
    await tester.pump();
  }

  bool nextEnabled(WidgetTester tester) {
    final ignore = tester.widget<IgnorePointer>(find
        .ancestor(of: find.byKey(_next), matching: find.byType(IgnorePointer))
        .first);
    return !ignore.ignoring;
  }

  Future<TestGesture> hold(WidgetTester tester) async {
    await tester.ensureVisible(find.byKey(_light));
    await tester.pump();
    return tester.startGesture(tester.getCenter(find.byKey(_light)));
  }

  /// Time passes in the same steps the timer takes.
  Future<void> wait(WidgetTester tester, int ms) async {
    for (var left = ms; left > 0; left -= 25) {
      await tester.pump(Duration(milliseconds: left < 25 ? left : 25));
    }
  }

  group('holding the light', () {
    testWidgets('a second of holding says about five words; release stops',
        (tester) async {
      await mount(tester);
      expect(find.text('Hold to talk'), findsOneWidget);
      final finger = await hold(tester);
      await wait(tester, 1000);
      expect(state.saidWords, 5);
      expect(find.text('Listening'), findsOneWidget);
      await finger.up();
      await tester.pump();
      expect(find.text('Hold to carry on'), findsOneWidget);
      await wait(tester, 1000);
      expect(state.saidWords, 5, reason: 'stopped');
      expect(state.finished, isFalse);
    });

    testWidgets('holding again carries on from there', (tester) async {
      await mount(tester);
      var finger = await hold(tester);
      await wait(tester, 700);
      await finger.up();
      expect(state.saidWords, 4);
      await wait(tester, 500);
      finger = await hold(tester);
      await wait(tester, 700);
      expect(state.saidWords, 8);
      await finger.up();
      await wait(tester, 400);
      expect(state.saidWords, 8);
    });

    testWidgets('the light stops speaking when held no longer', (tester) async {
      await mount(tester);
      LightAnchor anchor() =>
          tester.widget<LightAnchor>(find.byType(LightAnchor));
      expect(anchor().pulsing, isTrue);
      expect(anchor().speaking, isFalse);
      final finger = await hold(tester);
      await wait(tester, 400);
      expect(anchor().speaking, isTrue);
      await finger.up();
      await wait(tester, 300);
      expect(anchor().speaking, isFalse);
    });

    testWidgets('a hold starts with a light tap of the phone', (tester) async {
      await mount(tester);
      final finger = await hold(tester);
      expect(haptics, ['HapticFeedbackType.lightImpact']);
      await finger.up();
    });

    testWidgets('a tap under 260 ms plays to the end', (tester) async {
      await mount(tester);
      final finger = await hold(tester);
      await wait(tester, 200);
      await finger.up();
      await wait(tester, 175 * (state.story.words.length + 2));
      expect(state.finished, isTrue);
    });

    testWidgets('a cancelled pointer pauses, even a short one', (tester) async {
      await mount(tester);
      final finger = await hold(tester);
      await wait(tester, 700);
      await finger.cancel();
      await tester.pump();
      final said = state.saidWords;
      expect(said, 4);
      expect(find.text('Hold to carry on'), findsOneWidget);
      await wait(tester, 700);
      expect(state.saidWords, said);

      final again = await hold(tester);
      await wait(tester, 100);
      await again.cancel();
      await wait(tester, 700);
      expect(state.saidWords, lessThan(said + 2));
    });

    testWidgets('the app going inactive pauses, even a played-out tap',
        (tester) async {
      await mount(tester);
      final finger = await hold(tester);
      await wait(tester, 100);
      await finger.up(); // a tap: it plays on by itself
      await wait(tester, 700);
      final said = state.saidWords;
      expect(said, greaterThan(2));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      await wait(tester, 700);
      expect(state.saidWords, said);
      expect(find.text('Hold to carry on'), findsOneWidget);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });

    testWidgets(
        'a finger whose lift never arrives does not block the next hold '
        'after the app went inactive', (tester) async {
      await mount(tester);
      final lost = await hold(tester);
      await wait(tester, 300);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      final said = state.saidWords;
      expect(find.text('Hold to carry on'), findsOneWidget);
      // The first finger never lifts (its up event was lost).
      final next = await tester
          .startGesture(tester.getCenter(find.byKey(_light)), pointer: 91);
      await wait(tester, 700);
      expect(state.saidWords, greaterThan(said + 2));
      expect(find.text('Listening'), findsOneWidget);
      await next.up();
      await lost.up();
    });
  });

  group('two fingers', () {
    Future<TestGesture> second(WidgetTester tester) => tester.startGesture(
        tester.getCenter(find.byKey(_light)) + const Offset(5, 5),
        pointer: 77);

    testWidgets(
        'a second finger taps while the first holds: the first '
        'lifting pauses', (tester) async {
      await mount(tester);
      final first = await hold(tester);
      await wait(tester, 500);
      final other = await second(tester);
      await wait(tester, 50);
      await other.up();
      await wait(tester, 300);
      expect(find.text('Listening'), findsOneWidget);
      await first.up();
      await tester.pump();
      final said = state.saidWords;
      await wait(tester, 700);
      expect(state.saidWords, said);
      expect(find.text('Hold to carry on'), findsOneWidget);
    });

    testWidgets('lifting in the other order pauses on the last',
        (tester) async {
      await mount(tester);
      final first = await hold(tester);
      await wait(tester, 500);
      final other = await second(tester);
      await wait(tester, 50);
      await first.up();
      await wait(tester, 300);
      expect(find.text('Listening'), findsOneWidget);
      await other.up();
      await tester.pump();
      final said = state.saidWords;
      await wait(tester, 700);
      expect(state.saidWords, said);
      expect(find.text('Hold to carry on'), findsOneWidget);
    });
  });

  group('the end', () {
    testWidgets('letting go after the last word still finishes',
        (tester) async {
      await mount(tester);
      final finger = await hold(tester);
      final n = state.story.words.length;
      await wait(tester, 175 * n + 60); // all said, finish not yet run
      expect(state.finished, isTrue);
      expect(find.text('Listening'), findsOneWidget);
      await finger.up();
      await wait(tester, 2000);
      expect(find.text('Hold to carry on'), findsNothing);
      expect(find.text(state.story.reply), findsOneWidget);
      expect(nextEnabled(tester), isTrue);
    });

    Future<void> playOut(WidgetTester tester) async {
      final finger = await hold(tester);
      await wait(tester, 100);
      await finger.up();
      await wait(tester, 175 * (state.story.words.length + 2));
    }

    testWidgets('Lumen replies, then See what it kept opens', (tester) async {
      await mount(tester);
      expect(nextEnabled(tester), isFalse);
      await tester.tap(find.byKey(_next), warnIfMissed: false);
      expect(nexts, 0);

      await playOut(tester);
      expect(find.text('Lumen'), findsNothing, reason: 'not before 550 ms');
      await wait(tester, 560);
      expect(find.text(state.story.reply), findsOneWidget);
      expect(find.text('Lumen'), findsOneWidget);
      expect(nextEnabled(tester), isFalse);
      await wait(tester, 800);
      expect(nextEnabled(tester), isTrue);
      await tester.tap(find.byKey(_next));
      expect(nexts, 1);
      expect(find.text('See what it kept'), findsOneWidget);
    });

    testWidgets('nothing is left running afterwards', (tester) async {
      await mount(tester, still: true);
      await playOut(tester);
      await wait(tester, 1500);
      await tester.pumpAndSettle();
      expect(tester.binding.transientCallbackCount, 0);
    });
  });

  group('the choices', () {
    testWidgets('picking another thought changes the words', (tester) async {
      await mount(tester);
      expect(find.text('Someone I love is moving away'), findsOneWidget);
      await tester.tap(find.text('Work is taking over'));
      await tester.pump();
      expect(state.story.chip, 'Work is taking over');
      expect(find.bySemanticsLabel(RegExp('Atlas demo is Thursday')),
          findsOneWidget);
      expect(find.bySemanticsLabel(RegExp("Maya's moving")), findsNothing);
    });

    testWidgets('they go once speaking starts, and cannot be picked',
        (tester) async {
      await mount(tester, still: true);
      final chip = find.text('Work is taking over');
      final finger = await hold(tester);
      await wait(tester, 400);
      await finger.up();
      await tester.pumpAndSettle();
      expect(
          tester
              .getSize(find
                  .ancestor(
                      of: find.byKey(const Key('talkChips')),
                      matching: find.byType(ClipRect))
                  .first)
              .height,
          0);
      await tester.tap(chip, warnIfMissed: false);
      await tester.pump();
      expect(state.story.chip, 'Someone I love is moving away');
    });
  });

  group('for everyone', () {
    testWidgets('the light is labelled, and a tap plays to the end',
        (tester) async {
      final semantics = tester.ensureSemantics();
      await mount(tester);
      final node = tester.getSemantics(find.byKey(_light));
      expect(node.label, 'Hold to speak');
      expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      expect(node.getSemanticsData().flagsCollection.isButton, isTrue);
      tester.semantics.tap(find.semantics.byLabel("Hold to speak"));
      await wait(tester, 175 * (state.story.words.length + 2));
      expect(state.finished, isTrue);
      semantics.dispose();
    });

    testWidgets('targets are 44 pt, labelled; the headline breaks in two',
        (tester) async {
      final semantics = tester.ensureSemantics();
      await mount(tester, still: true);
      await tester.pumpAndSettle();
      await expectLater(tester, meetsGuideline(iOSTapTargetGuideline));
      await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
      expect(find.text('No blank page.\nJust say it.'), findsOneWidget);
      semantics.dispose();
    });

    testWidgets('at larger text the headline wraps by itself', (tester) async {
      await mount(tester, still: true, textScale: 1.5);
      expect(find.text('No blank page. Just say it.'), findsOneWidget);
    });

    testWidgets('reduced motion: words need no animation', (tester) async {
      await mount(tester, still: true);
      final finger = await hold(tester);
      await wait(tester, 400);
      await finger.up();
      await tester.pump();
      expect(find.byWidgetPredicate((w) => w is ImageFiltered && w.enabled),
          findsNothing);
      await tester.pumpAndSettle();
    });
  });

  group('fits', () {
    for (final (name, size, scale) in [
      ('375 x 667', const Size(375, 667), 1.0),
      ('375 x 667 at 200% text', const Size(375, 667), 2.0),
      ('390 x 844', const Size(390, 844), 1.0),
    ]) {
      testWidgets(name, (tester) async {
        await mount(tester, size: size, still: true, textScale: scale);
        for (var i = 0; i < introStories.length; i++) {
          state.pick(i);
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
        }
        // The longest story, spoken to the end, with the reply above the light.
        state.pick(1);
        final finger = await hold(tester);
        await wait(tester, 100);
        await finger.up();
        await wait(tester, 175 * (state.story.words.length + 2) + 1500);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final reply = find.text(state.story.reply);
        expect(reply, findsOneWidget);
        if (scale == 1) {
          // Nothing to scroll to: the reply is above the light, on screen.
          expect(tester.getRect(reply).bottom,
              lessThan(tester.getRect(find.byKey(_light)).top));
          expect(tester.getRect(find.byKey(_next)).bottom,
              lessThanOrEqualTo(size.height));
        }
      });
    }
  });
}
