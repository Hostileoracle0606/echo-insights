import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/logic/intro_stories.dart';
import 'package:lumen/providers/privacy_screen_provider.dart';
import 'package:lumen/services/key_setup_service.dart' show OldRows;
import 'package:lumen/screens/privacy/who_hears_you_screen.dart';
import 'package:lumen/screens/welcome/light.dart';
import 'package:lumen/screens/welcome/scene_forget.dart';
import 'package:lumen/theme/lumen_theme.dart';

const _next = Key('welcomeNext');

Key _row(int i) => Key('keepRow$i');

/// Anything that reads or marks the "Who hears you" gate is written down.
final kPrivacyScreenTouched = <String>[];

class _Seen extends PrivacyScreenSeen {
  @override
  Future<bool> build() async {
    kPrivacyScreenTouched.add('read');
    return false;
  }

  @override
  Future<void> markSeen() async => kPrivacyScreenTouched.add('marked');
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

  late IntroState state;
  late int nexts;
  late List<String> haptics;

  setUp(() {
    state = IntroState();
    nexts = 0;
    haptics = [];
    kPrivacyScreenTouched.clear();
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
    await tester.pumpWidget(ProviderScope(
      overrides: [privacyScreenSeenProvider.overrideWith(_Seen.new)],
      child: MaterialApp(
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
            scene: 4,
            child: ForgetScene(state: state, onNext: () => nexts++),
          ),
        ),
      ),
    ));
    await tester.pump(const Duration(seconds: 2));
  }

  Finder inRow(int i, Finder f) =>
      find.descendant(of: find.byKey(_row(i)), matching: f);
  Finder remove(int i) => find.descendant(
      of: find.byKey(_row(i)),
      matching: find.bySemanticsLabel(RegExp('^Remove ')));

  /// One frame to start what a tap began, then long enough to finish it.
  Future<void> settle(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
  }

  Future<void> ask(WidgetTester tester, int i) async {
    await tester.tap(remove(i));
    await settle(tester);
  }

  LightAnchor anchor(WidgetTester tester) =>
      tester.widget<LightAnchor>(find.byType(LightAnchor));

  testWidgets('shows the headline, the four memories and the switch',
      (tester) async {
    await mount(tester);
    expect(find.text('It lets go\nwhen you ask.'), findsOneWidget);
    expect(find.text('You decide what stays. Try removing something.'),
        findsOneWidget);
    for (var i = 0; i < 4; i++) {
      final fact = state.story.facts[i];
      expect(inRow(i, find.text(fact.name)), findsOneWidget);
      expect(inRow(i, find.text(fact.fact)), findsOneWidget);
    }
    expect(find.text('Off the record'), findsOneWidget);
    expect(find.text('Lumen is keeping what matters.'), findsOneWidget);
    expect(find.text('Who hears you?'), findsOneWidget);
    expect(find.text('Make it mine'), findsOneWidget);
    expect(find.byKey(_next), findsOneWidget);
  });

  for (final (name, size, scale) in [
    ('a short phone', const Size(375, 667), 1.0),
    ('large text', const Size(390, 844), 2.0),
  ]) {
    testWidgets('the headline wraps on its own on $name', (tester) async {
      await mount(tester, size: size, textScale: scale, still: true);
      expect(find.text('It lets go when you ask.'), findsOneWidget);
    });
  }

  group('removing', () {
    testWidgets('the cross asks, with Keep and Forget for a person',
        (tester) async {
      await mount(tester);
      await ask(tester, 0);
      expect(inRow(0, find.text('Keep')), findsOneWidget);
      expect(inRow(0, find.text('Forget')), findsOneWidget);
      expect(inRow(0, find.text("Lumen won't bring them up again.")),
          findsOneWidget);
      expect(remove(0), findsNothing);
      // The others are still as they were.
      expect(remove(1), findsOneWidget);
      expect(find.text('Keep'), findsOneWidget);
    });

    testWidgets('a thing asks with Remove', (tester) async {
      await mount(tester);
      await ask(tester, 1);
      expect(inRow(1, find.text('Remove')), findsOneWidget);
      expect(inRow(1, find.text('Forget')), findsNothing);
      expect(
          inRow(1, find.text('Lumen will stop using this.')), findsOneWidget);
    });

    testWidgets('asking about another row puts the first one back',
        (tester) async {
      await mount(tester);
      await ask(tester, 0);
      await ask(tester, 2);
      expect(inRow(0, find.text('Keep')), findsNothing);
      expect(inRow(0, find.text(state.story.facts[0].fact)), findsOneWidget);
      expect(inRow(2, find.text('Keep')), findsOneWidget);
    });

    testWidgets('Keep restores the row and removes nothing', (tester) async {
      await mount(tester);
      await ask(tester, 0);
      await tester.tap(inRow(0, find.text('Keep')));
      await settle(tester);
      expect(inRow(0, find.text('Keep')), findsNothing);
      expect(inRow(0, find.text(state.story.facts[0].fact)), findsOneWidget);
      expect(remove(0), findsOneWidget);
      expect(state.removed, isEmpty);
      expect(haptics, isEmpty);
    });

    testWidgets('Forget removes the person and says so', (tester) async {
      await mount(tester);
      await ask(tester, 0);
      await tester.tap(inRow(0, find.text('Forget')));
      await settle(tester);
      expect(state.removed, {0});
      expect(haptics, ['HapticFeedbackType.lightImpact']);
      expect(find.text("Maya is forgotten. Lumen won't bring them up again."),
          findsOneWidget);
      // Gone from the screen, the touch and the reader.
      expect(tester.getSize(find.byKey(_row(0))).height, 0);
      expect(find.text('Maya', skipOffstage: true).hitTestable(), findsNothing);
      // And the others no longer say their name.
      expect(inRow(1, find.text('Where someone is going.')), findsOneWidget);
      expect(find.text('Where Maya is going.'), findsNothing);
    });

    testWidgets('removing a thing leaves the other rows alone', (tester) async {
      await mount(tester);
      await ask(tester, 1);
      await tester.tap(inRow(1, find.text('Remove')));
      await settle(tester);
      expect(find.text('Brooklyn is removed. Lumen will stop using this.'),
          findsOneWidget);
      expect(inRow(0, find.text(state.story.facts[0].fact)), findsOneWidget);
    });

    testWidgets('the last thing removed is the one told about', (tester) async {
      await mount(tester);
      await ask(tester, 1);
      await tester.tap(inRow(1, find.text('Remove')));
      await settle(tester);
      await ask(tester, 2);
      await tester.tap(inRow(2, find.text('Remove')));
      await settle(tester);
      expect(find.textContaining('Brooklyn is removed'), findsNothing);
      expect(find.text('Packing is removed. Lumen will stop using this.'),
          findsOneWidget);
    });

    testWidgets('every row can go, and the screen still works', (tester) async {
      await mount(tester, size: const Size(375, 667));
      for (var i = 0; i < 4; i++) {
        await ask(tester, i);
        await tester.tap(inRow(i, find.text(i == 0 ? 'Forget' : 'Remove')));
        await settle(tester);
      }
      expect(state.removed, {0, 1, 2, 3});
      expect(tester.takeException(), isNull);
      for (var i = 0; i < 4; i++) {
        expect(remove(i).hitTestable(), findsNothing);
      }
      await tester.tap(find.byKey(const Key('offTheRecord')));
      await settle(tester);
      expect(anchor(tester).look, LightLook.hollow);
      await tester.ensureVisible(find.byKey(_next));
      await tester.tap(find.byKey(_next));
      expect(nexts, 1);
    });

    testWidgets('VoiceOver hears the question as it appears', (tester) async {
      await mount(tester);
      expect(tester.takeAnnouncements(), isEmpty);
      await ask(tester, 0);
      expect(tester.takeAnnouncements().map((a) => a.message),
          ["Maya. Lumen won't bring them up again."]);
      await ask(tester, 1);
      expect(tester.takeAnnouncements().map((a) => a.message),
          ['Brooklyn. Lumen will stop using this.']);
    });

    testWidgets('with every memory gone, the list leaves no bar behind',
        (tester) async {
      await mount(tester);
      final bar = find.descendant(
          of: find.byKey(const Key('keepList')),
          matching: find.byType(DecoratedBox));
      for (var i = 0; i < 4; i++) {
        expect(tester.getSize(bar.first).height, greaterThan(40));
        await ask(tester, i);
        await tester.tap(inRow(i, find.text(i == 0 ? 'Forget' : 'Remove')));
        await settle(tester);
      }
      expect(tester.getSize(bar.first).height, 0);
    });

    testWidgets('leaving the scene brings the memories back', (tester) async {
      await mount(tester);
      await ask(tester, 0);
      await tester.tap(inRow(0, find.text('Forget')));
      await settle(tester);
      await tester.pumpWidget(const SizedBox());
      expect(state.removed, isEmpty);
      expect(state.factText(1), state.story.facts[1].fact);
    });
  });

  group('off the record', () {
    testWidgets('the switch turns the light hollow and says why',
        (tester) async {
      await mount(tester);
      expect(anchor(tester).look, LightLook.plain);
      final before = tester.getCenter(find.byType(LightAnchor));
      await tester.tap(find.byKey(const Key('offTheRecord')));
      await settle(tester);
      expect(anchor(tester).look, LightLook.hollow);
      expect(
          find.text("Lumen won't save what you say while this is on. "
              'Your voice still goes to Google so Lumen can answer.'),
          findsOneWidget);
      expect(find.text('Lumen is keeping what matters.'), findsNothing);
      // The thumb moved 24 to the right, and the light is on it.
      final after = tester.getCenter(find.byType(LightAnchor));
      expect(after.dx - before.dx, 24);
      final stage = tester.state<LightStageState>(find.byType(LightStage));
      expect(stage.light.center, within(distance: .5, from: after));

      await tester.tap(find.byKey(const Key('offTheRecord')));
      await settle(tester);
      expect(anchor(tester).look, LightLook.plain);
      expect(find.text('Lumen is keeping what matters.'), findsOneWidget);
      expect(tester.getCenter(find.byType(LightAnchor)), before);
    });

    testWidgets('it is a switch for VoiceOver', (tester) async {
      final handle = tester.ensureSemantics();
      await mount(tester);
      Matcher isSwitch(bool on) => matchesSemantics(
            label: 'Off the record',
            // iOS drops a switch's value, so the line is its hint.
            hint: on
                ? "Lumen won't save what you say while this is on. "
                    'Your voice still goes to Google so Lumen can answer.'
                : 'Lumen is keeping what matters.',
            hasToggledState: true,
            isToggled: on,
            // Without these iOS reads the switch as dimmed.
            hasEnabledState: true,
            isEnabled: true,
            hasTapAction: true,
          );
      const key = Key('offTheRecord');
      expect(tester.getSemantics(find.byKey(key)), isSwitch(false));
      await tester.tap(find.byKey(key));
      await settle(tester);
      expect(tester.getSemantics(find.byKey(key)), isSwitch(true));
      handle.dispose();
    });

    // The hint is spoken when the switch is reached, so the line is also said
    // as it changes.
    testWidgets('VoiceOver hears what the switch now means', (tester) async {
      await mount(tester);
      await tester.tap(find.byKey(const Key('offTheRecord')));
      await settle(tester);
      expect(tester.takeAnnouncements().map((a) => a.message), [
        "Lumen won't save what you say while this is on. "
            'Your voice still goes to Google so Lumen can answer.'
      ]);
      await tester.tap(find.byKey(const Key('offTheRecord')));
      await settle(tester);
      expect(tester.takeAnnouncements().map((a) => a.message),
          ['Lumen is keeping what matters.']);
    });

    testWidgets('the glide takes time, and none when motion is reduced',
        (tester) async {
      await mount(tester);
      final before = tester.getCenter(find.byType(LightAnchor));
      await tester.tap(find.byKey(const Key('offTheRecord')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      final mid = tester.getCenter(find.byType(LightAnchor)).dx - before.dx;
      expect(mid, inExclusiveRange(0, 24));
      await settle(tester);
      expect(tester.getCenter(find.byType(LightAnchor)).dx - before.dx, 24);
    });

    testWidgets('with reduced motion nothing moves over time', (tester) async {
      await mount(tester, still: true);
      final before = tester.getCenter(find.byType(LightAnchor));
      await tester.tap(find.byKey(const Key('offTheRecord')));
      await tester.pump();
      expect(tester.getCenter(find.byType(LightAnchor)).dx - before.dx, 24);
      await ask(tester, 0);
      await tester.tap(inRow(0, find.text('Forget')));
      await tester.pump();
      expect(tester.getSize(find.byKey(_row(0))).height, 0);
      expect(tester.binding.transientCallbackCount, 0);
    });
  });

  group('who hears you', () {
    testWidgets('opens the real screen, sealed, with no way to continue',
        (tester) async {
      await mount(tester);
      await tester.tap(find.byKey(const Key('whoHearsYou')));
      await tester.pumpAndSettle();
      final screen =
          tester.widget<WhoHearsYouScreen>(find.byType(WhoHearsYouScreen));
      expect(screen.sealedAccount, isTrue);
      expect(screen.oldRows, OldRows.none);
      expect(screen.firstTime, isFalse);
      expect(find.byKey(const Key('privacyContinue')), findsNothing);
      expect(find.text('Got it, start'), findsNothing);
      expect(find.byKey(const Key('party_google')), findsOneWidget);

      await tester.tap(find.byKey(const Key('privacyClose')));
      await tester.pumpAndSettle();
      expect(find.byType(WhoHearsYouScreen), findsNothing);
      expect(find.text('It lets go\nwhen you ask.'), findsOneWidget);
      expect(kPrivacyScreenTouched, isEmpty);
    });
  });

  testWidgets('Make it mine only asks to go on', (tester) async {
    await mount(tester);
    await tester.tap(find.byKey(_next));
    expect(nexts, 1);
  });

  group('fits', () {
    for (final (name, size, scale) in [
      ('375 x 667', const Size(375, 667), 1.0),
      ('375 x 667 at 200% text', const Size(375, 667), 2.0),
      ('390 x 844 at 200% text', const Size(390, 844), 2.0),
    ]) {
      testWidgets(name, (tester) async {
        await mount(tester, size: size, textScale: scale, still: true);
        await ask(tester, 0);
        expect(tester.takeException(), isNull);
        await tester.tap(inRow(0, find.text('Forget')));
        await tester.pump();
        await tester.ensureVisible(find.byKey(const Key('offTheRecord')));
        await tester.tap(find.byKey(const Key('offTheRecord')));
        await tester.pump();
        expect(tester.takeException(), isNull);
        await tester.ensureVisible(find.byKey(_next));
        await tester.pump();
        final stage = tester.state<LightStageState>(find.byType(LightStage));
        expect(
            stage.light.center,
            within(
                distance: .5,
                from: tester.getCenter(find.byType(LightAnchor))));
      });
    }

    testWidgets('controls are 44 pt and labelled', (tester) async {
      final handle = tester.ensureSemantics();
      await mount(tester, still: true);
      await ask(tester, 0);
      await expectLater(tester, meetsGuideline(iOSTapTargetGuideline));
      await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
      expect(find.bySemanticsLabel('Remove Brooklyn'), findsOneWidget);
      handle.dispose();
    });
  });
}
