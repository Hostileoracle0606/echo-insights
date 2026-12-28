// The introduction: a film that follows Lumen's voice, or a thumb.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:lumen/audio/clip_player.dart';
import 'package:lumen/audio/voice_engine.dart';
import 'package:lumen/screens/privacy/who_hears_you_screen.dart';
import 'package:lumen/screens/setup/microphone_screen.dart';
import 'package:lumen/screens/welcome/film/film_controller.dart';
import 'package:lumen/screens/welcome/welcome_screen.dart';
import 'package:lumen/services/intro_seen_store.dart';
import 'package:lumen/theme/lumen_theme.dart';

class _Clip implements ClipPlayer {
  bool plays = true;
  double? heard = 0;
  final calls = <String>[];

  @override
  Future<bool> play(String asset,
      {double at = 0, bool narration = false}) async {
    calls.add('play ${at.toStringAsFixed(0)}');
    return plays;
  }

  @override
  Future<double?> position() async => heard;
  @override
  Future<void> stop() async => calls.add('stop');
}

class _Store implements IntroSeenStore {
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

Future<void> _run(WidgetTester tester, double seconds) async {
  for (var i = 0; i < seconds * 20; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  group('the film', () {
    late _Clip clip;
    late FilmController film;
    setUp(() {
      clip = _Clip()..heard = null;
      film = FilmController(vsync: const TestVSync(), clip: clip);
    });

    testWidgets('plays on without a voice, with the words written out',
        (tester) async {
      clip.plays = false;
      film.play();
      await _run(tester, 10);
      expect(film.time, closeTo(10, .5));
      expect(film.captions, 1);
      film.dispose();
    });

    testWidgets('goes to where the voice is', (tester) async {
      film.play();
      clip.heard = 20;
      await _run(tester, 1);
      expect(film.time, closeTo(20, 1.2));
      expect(film.captions, 0, reason: 'being said, so not written');
      film.dispose();
    });

    testWidgets('ends at the end, and silences the voice', (tester) async {
      film.jump(filmEnd - 1);
      film.play();
      await _run(tester, 3);
      expect(film.time, filmEnd);
      expect(film.playing, isFalse);
      expect(clip.calls.last, 'stop');
      film.dispose();
    });

    testWidgets('a thumb moves it; let go, the pane finishes and waits',
        (tester) async {
      film.dragStart();
      film.dragBy(FilmController.pointsPerSecond * 12);
      await _run(tester, 1);
      expect(film.pane, Pane.words);
      film.dragEnd(0);
      await _run(tester, 12);
      expect(film.time, closeTo(Pane.words.rest, .01));
      expect(clip.calls, isEmpty);
      film.dispose();
    });

    testWidgets('under Reduce Motion it turns page by page', (tester) async {
      film.calm = true;
      film.play();
      expect(film.time, Pane.start.rest);
      film.play();
      expect(film.time, Pane.words.rest);
      film.dragEnd(-200);
      expect(film.time, Pane.start.rest);
      expect(clip.calls, isEmpty);
      film.dispose();
    });
  });

  group('the introduction', () {
    late _Clip clip;
    late _Store store;
    late GoRouter router;
    var settings = 0;

    Future<void> mount(WidgetTester tester,
        {MicPermission before = MicPermission.notAsked,
        bool allows = true,
        IntroProgress progress = IntroProgress.none}) async {
      tester.view
        ..physicalSize = const Size(390, 844)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      clip = _Clip()..plays = false;
      store = _Store();
      router = GoRouter(initialLocation: '/welcome', routes: [
        GoRoute(path: '/welcome', builder: (_, __) => const WelcomeScreen()),
        for (final path in ['/first', '/auth/login'])
          GoRoute(path: path, builder: (_, __) => Text(path)),
      ]);
      addTearDown(router.dispose);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          clipPlayerProvider.overrideWithValue(clip),
          introSeenProvider.overrideWithValue(IntroSeen(store, progress)),
          micPermissionProvider.overrideWithValue(() async => before),
          askForMicProvider.overrideWithValue(() async => allows),
          openSettingsProvider.overrideWithValue(() async {
            settings++;
            return true;
          }),
        ],
        child:
            MaterialApp.router(theme: LumenTheme.light(), routerConfig: router),
      ));
      await _run(tester, 1);
    }

    Future<void> toTheEnd(WidgetTester tester) async {
      await tester.tap(find.byKey(const Key('welcomeShow')));
      await _run(tester, 8);
      expect(store.writes, 0);
      await tester.tap(find.byKey(const Key('welcomeSkip')));
      await _run(tester, 4);
    }

    testWidgets('skipping lands on the first conversation, and marks it seen',
        (tester) async {
      await mount(tester);
      await toTheEnd(tester);
      expect(store.last, IntroProgress.introduction);
      expect(find.text("Begin when you're ready"), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('who hears you comes before the microphone and the talking',
        (tester) async {
      await mount(tester);
      await toTheEnd(tester);
      await tester.tap(find.byKey(const Key('welcomeBegin')));
      await _run(tester, 1);
      expect(find.byType(WhoHearsYouScreen), findsOneWidget);
      await tester.tap(find.byKey(const Key('privacyContinue')));
      await _run(tester, 1);
      expect(find.text('/first'), findsOneWidget);
    });

    testWidgets('closing who hears you begins nothing', (tester) async {
      await mount(tester);
      await toTheEnd(tester);
      await tester.tap(find.byKey(const Key('welcomeBegin')));
      await _run(tester, 1);
      Navigator.of(tester.element(find.byType(WhoHearsYouScreen))).pop();
      await _run(tester, 1);
      expect(find.text('/first'), findsNothing);
      expect(find.text("Begin when you're ready"), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('without the microphone: Settings, or typing', (tester) async {
      await mount(tester, allows: false);
      await toTheEnd(tester);
      await tester.tap(find.byKey(const Key('welcomeBegin')));
      await _run(tester, 1);
      await tester.tap(find.byKey(const Key('privacyContinue')));
      await _run(tester, 1);
      expect(find.text('/first'), findsNothing);
      expect(find.text("Begin when you're ready"), findsNothing);
      await tester.tap(find.byKey(const Key('welcomeSettings')));
      expect(settings, 1);
      await tester.tap(find.byKey(const Key('welcomeType')));
      await _run(tester, 1);
      expect(find.text('/first'), findsOneWidget);
    });

    testWidgets('opened again, it is where the talking begins', (tester) async {
      await mount(tester, progress: IntroProgress.introduction);
      await _run(tester, 2);
      expect(find.text("Begin when you're ready"), findsOneWidget);
      expect(store.writes, 0);
      await tester.tap(find.byKey(const Key('welcomeSignIn')));
      await _run(tester, 1);
      expect(find.text('/auth/login'), findsOneWidget);
    });

    testWidgets('someone with an account goes to sign in', (tester) async {
      await mount(tester);
      await tester.tap(find.byKey(const Key('welcomeHaveAccount')));
      await _run(tester, 1);
      expect(find.text('/auth/login'), findsOneWidget);
      expect(store.last, IntroProgress.account);
    });
  });
}
