// The one way to get ready for a conversation: who hears you, then the key,
// then the microphone. Each step skips itself once done; stopping at any of
// them starts nothing.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:lumen/audio/voice_engine.dart' show MicPermission;
import 'package:lumen/crypto/lumen_crypto.dart';
import 'package:lumen/crypto_ui/key_gate.dart';
import 'package:lumen/crypto_ui/recovery_setup_screen.dart';
import 'package:lumen/providers/auth_provider.dart';
import 'package:lumen/providers/key_manager_provider.dart';
import 'package:lumen/providers/privacy_screen_provider.dart';
import 'package:lumen/providers/supabase_provider.dart';
import 'package:lumen/screens/privacy/who_hears_you_screen.dart';
import 'package:lumen/screens/setup/microphone_screen.dart';
import 'package:lumen/screens/setup/prepare_for_conversation.dart';
import 'package:lumen/services/key_setup_service.dart';
import 'package:lumen/theme/lumen_theme.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'support/fake_key_backend.dart';

// Broken into two lines at normal text size, as the prototype balances it.
const _listens = 'Lumen listens\nwhen the light is on.';
const _inSettings =
    'The microphone is off for Lumen. To turn it on, open Settings, then '
    'Lumen, then Microphone.';

class _Seen extends PrivacyScreenSeen {
  _Seen(this.seen);
  bool seen;
  int marked = 0;

  @override
  Future<bool> build() async => seen;

  @override
  Future<void> markSeen() async {
    marked += 1;
    seen = true;
    state = const AsyncData(true);
  }
}

/// The native side of the microphone.
class _Mic {
  String permission = 'undetermined';
  bool answer = true;
  bool broken = false;
  final calls = <String>[];

  int get asked => calls.where((c) => c == 'requestMicPermission').length;

  void listen(WidgetTester t) {
    const channel = MethodChannel('lumen/voice_engine');
    final messenger = t.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (broken) throw PlatformException(code: 'voice_engine');
      return switch (call.method) {
        'micPermission' => permission,
        'requestMicPermission' => answer,
        _ => null,
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  }
}

class _Pushes extends NavigatorObserver {
  int count = 0;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      count += 1;
}

class _Harness {
  final backend = FakeKeyBackend();
  final keys = FakeKeyManager();
  final seen = _Seen(false);
  final mic = _Mic();
  final pushes = _Pushes();

  /// What each call came to, in the order they ended.
  final results = <bool>[];
  final errors = <Object>[];

  /// Turned off to take the calling widget out of the tree.
  final caller = ValueNotifier(true);

  Widget get _caller => Scaffold(
        body: ValueListenableBuilder(
          valueListenable: caller,
          builder: (_, there, __) => there
              ? Consumer(builder: (context, ref, _) {
                  ref.watch(authProvider);
                  return TextButton(
                    key: const Key('go'),
                    onPressed: () async {
                      try {
                        results.add(await prepareForConversation(context, ref));
                      } catch (error) {
                        errors.add(error);
                      }
                    },
                    child: const Text('go'),
                  );
                })
              : const SizedBox.shrink(),
        ),
      );

  Widget _scope(Widget child, List<Override> more) => ProviderScope(
        overrides: [
          supabaseClientProvider.overrideWithValue(backend.client),
          keyManagerProvider.overrideWithValue(keys),
          authProvider.overrideWith((ref) => Stream.value(const User(
                id: fakeUserId,
                appMetadata: {},
                userMetadata: {},
                aud: 'authenticated',
                createdAt: '2026-12-18T00:00:00Z',
              ))),
          privacyScreenSeenProvider.overrideWith(() => seen),
          ...more,
        ],
        child: child,
      );

  Widget _still(BuildContext context, Widget? child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(disableAnimations: true),
        child: child!,
      );

  Widget app({Key? key, List<Override> overrides = const []}) => _scope(
        MaterialApp(
          key: key,
          theme: LumenTheme.light(),
          builder: _still,
          navigatorObservers: [pushes],
          home: _caller,
        ),
        overrides,
      );

  Widget routed(GoRouter router) => _scope(
        MaterialApp.router(
          theme: LumenTheme.light(),
          builder: _still,
          routerConfig: router,
        ),
        const [],
      );

  Future<void> start(WidgetTester t, {Widget? widget}) async {
    mic.listen(t);
    t.view
      ..physicalSize = const Size(390, 844)
      ..devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(widget ?? app());
    await t.pump();
  }

  /// Keys on this phone and the account flagged, as after a finished setup.
  Future<void> haveKeys() async {
    final account = await keys.createAccountKeys(fakeUserId);
    final client = backend.client;
    await KeySetupService(
      keys: keys,
      rpc: (fn, [p]) => client.rpc(fn, params: p),
      readBundle: () async => null,
      userId: () => fakeUserId,
    ).upload(account);
  }
}

Future<void> _settle(WidgetTester t) async {
  await t
      .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
  await t.pumpAndSettle();
}

Future<void> _tap(WidgetTester t, Finder finder) async {
  await t.ensureVisible(finder);
  await t.pump();
  await t.tap(finder);
  await _settle(t);
}

Future<void> _call(WidgetTester t) => _tap(t, find.byKey(const Key('go')));

/// Writes the words down and types back the ones asked for.
Future<void> _finishKeySetup(WidgetTester t) async {
  await _tap(t, find.byKey(const Key('explainContinue')));
  final words = [
    for (var i = 0; i < 12; i++)
      t.widget<Text>(find.byKey(Key('phraseWord-$i'))).data!.split(' ').last,
  ];
  await _tap(t, find.byKey(const Key('phraseContinue')));
  for (var i = 0; i < 3; i++) {
    final field = find.byKey(Key('confirmField-$i'));
    await t.ensureVisible(field);
    final label = t
        .widget<TextField>(
            find.descendant(of: field, matching: find.byType(TextField)))
        .decoration!
        .labelText!;
    await t.enterText(field, words[int.parse(label.split(' ').last) - 1]);
  }
  await _tap(t, find.byKey(const Key('confirmSubmit')));
}

void main() {
  testWidgets(
      'all three missing: who hears you, then the key, then the '
      'microphone, then true', (t) async {
    final h = _Harness();
    await h.start(t);
    await _call(t);

    expect(find.byType(WhoHearsYouScreen), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const Key('privacyContinue')),
        matching: find.text('Got it'),
      ),
      findsOneWidget,
    );
    expect(h.seen.marked, 1, reason: 'seen as soon as it is shown');
    expect(find.byType(RecoverySetupScreen), findsNothing);

    await _tap(t, find.byKey(const Key('privacyContinue')));
    expect(find.byType(RecoverySetupScreen), findsOneWidget);
    expect(find.byType(MicrophoneScreen), findsNothing);
    expect(h.mic.calls, isEmpty, reason: 'nothing about the mic before keys');

    await _finishKeySetup(t);
    expect(find.byType(RecoverySetupScreen), findsNothing);
    expect(find.text(_listens), findsOneWidget);
    expect(h.mic.asked, 0, reason: 'the screen explains before it asks');
    expect(h.results, isEmpty);

    await _tap(t, find.text('Turn on the microphone'));
    expect(find.byType(MicrophoneScreen), findsNothing);
    expect(h.mic.asked, 1);
    expect(h.results, [true]);
  });

  testWidgets('everything done: true, and nothing is pushed', (t) async {
    final h = _Harness()
      ..seen.seen = true
      ..mic.permission = 'granted';
    await h.start(t);
    await h.haveKeys();
    final before = h.pushes.count;
    await _call(t);
    expect(h.results, [true]);
    expect(h.pushes.count, before);
  });

  testWidgets(
      'stopping at any step goes no further, and the next call shows '
      'only what is still missing', (t) async {
    final h = _Harness();
    await h.start(t);

    // Closing who hears you: nothing after it.
    await _call(t);
    await _tap(t, find.byKey(const Key('privacyClose')));
    expect(h.results, [false]);
    expect(find.byType(RecoverySetupScreen), findsNothing);
    expect(find.byType(MicrophoneScreen), findsNothing);

    // It was seen: the key comes next. Not now: no microphone.
    await _call(t);
    expect(find.byType(WhoHearsYouScreen), findsNothing);
    expect(find.byType(RecoverySetupScreen), findsOneWidget);
    await _tap(t, find.byKey(const Key('explainBack')));
    expect(h.results, [false, false]);
    expect(find.byType(MicrophoneScreen), findsNothing);
    expect(h.mic.calls, isEmpty);
    expect(h.keys.isUnlocked, isFalse, reason: 'no key was made');

    // The key again; this time it is finished, and the microphone put off.
    await _call(t);
    await _finishKeySetup(t);
    await _tap(t, find.text('Not now'));
    expect(h.results, [false, false, false]);
    expect(h.mic.asked, 0);

    // Only the microphone is left.
    await _call(t);
    expect(find.byType(WhoHearsYouScreen), findsNothing);
    expect(find.byType(RecoverySetupScreen), findsNothing);
    await _tap(t, find.text('Turn on the microphone'));
    expect(h.results, [false, false, false, true]);
  });

  testWidgets('a failed key check: the gate says so, and no microphone screen',
      (t) async {
    final h = _Harness()..seen.seen = true;
    h.backend.failBundleRead = true;
    await h.start(t);
    await _call(t);
    expect(h.results, [false]);
    expect(find.text(keyCheckFailedMessage), findsOneWidget);
    expect(find.byType(MicrophoneScreen), findsNothing);
    expect(h.mic.calls, isEmpty);
  });

  testWidgets(
      'refused: how to turn it on and Back to home, with no system '
      'prompt', (t) async {
    final h = _Harness()
      ..seen.seen = true
      ..mic.permission = 'denied';
    await h.start(t);
    await h.haveKeys();
    await _call(t);
    expect(find.text(_inSettings), findsOneWidget);
    expect(find.text('Turn on the microphone'), findsNothing);
    await _tap(t, find.text('Back to home'));
    expect(h.results, [false]);
    expect(h.mic.asked, 0);
  });

  testWidgets('Back to home goes home from a notebook', (t) async {
    final h = _Harness()
      ..seen.seen = true
      ..mic.permission = 'denied';
    final router = GoRouter(initialLocation: '/notebook/nb-1', routes: [
      GoRoute(
          path: '/dashboard',
          builder: (_, __) => const Scaffold(body: Text('home'))),
      GoRoute(path: '/notebook/:id', builder: (_, __) => h._caller),
    ]);
    addTearDown(router.dispose);
    await h.start(t, widget: h.routed(router));
    await h.haveKeys();
    await _call(t);
    await _tap(t, find.text('Back to home'));
    expect(find.text('home'), findsOneWidget);
    expect(find.byType(MicrophoneScreen), findsNothing);
    expect(h.results, [false]);
  });

  testWidgets('Turn on the microphone answered no: how to turn it on',
      (t) async {
    final h = _Harness()
      ..seen.seen = true
      ..mic.answer = false;
    await h.start(t);
    await h.haveKeys();
    await _call(t);
    await _tap(t, find.text('Turn on the microphone'));
    expect(find.text(_inSettings), findsOneWidget);
    expect(find.text('Back to home'), findsOneWidget);
    expect(h.results, isEmpty);
    await _tap(t, find.text('Back to home'));
    expect(h.results, [false]);
  });

  testWidgets('allowed in Settings: coming back carries on', (t) async {
    final h = _Harness()
      ..seen.seen = true
      ..mic.permission = 'denied';
    await h.start(t);
    await h.haveKeys();
    await _call(t);

    // Back without a change: still there.
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await _settle(t);
    expect(find.byType(MicrophoneScreen), findsOneWidget);

    h.mic.permission = 'granted';
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await _settle(t);
    expect(find.byType(MicrophoneScreen), findsNothing);
    expect(find.byKey(const Key('go')), findsOneWidget,
        reason: 'one screen popped, not the one under it too');
    expect(h.results, [true]);
  });

  testWidgets(
      'a microphone call that fails leaves it to the voice engine: no '
      'crash, no loop', (t) async {
    final h = _Harness()
      ..seen.seen = true
      ..mic.broken = true;
    await h.start(t);
    await h.haveKeys();
    await _call(t);
    expect(find.text('Turn on the microphone'), findsOneWidget);
    await _tap(t, find.text('Turn on the microphone'));
    expect(find.byType(MicrophoneScreen), findsNothing);
    expect(h.results, [true]);
  });

  testWidgets('two calls at once run one sequence', (t) async {
    final h = _Harness();
    await h.start(t);
    await t.tap(find.byKey(const Key('go')));
    await t.tap(find.byKey(const Key('go')));
    await _settle(t);
    expect(h.results, [false], reason: 'the second is turned away');
    expect(find.byType(WhoHearsYouScreen), findsOneWidget);
    expect(h.seen.marked, 1);
    await _tap(t, find.byKey(const Key('privacyClose')));
    expect(h.results, [false, false]);
    expect(find.byType(WhoHearsYouScreen), findsNothing);
  });

  testWidgets('it goes on when the widget that asked is gone', (t) async {
    final h = _Harness();
    await h.start(t);
    await _call(t);
    h.caller.value = false;
    await t.pump();
    expect(find.byKey(const Key('go'), skipOffstage: false), findsNothing);

    await _tap(t, find.byKey(const Key('privacyContinue')));
    await _finishKeySetup(t);
    await _tap(t, find.text('Turn on the microphone'));
    expect(h.errors, isEmpty);
    expect(h.results, [true]);
  });

  testWidgets('the screens going away ends the run, and the next call works',
      (t) async {
    final h = _Harness();
    await h.start(t, widget: h.app(key: const ValueKey('first')));
    await _call(t);
    expect(find.byType(WhoHearsYouScreen), findsOneWidget);

    // As when the router is rebuilt: the navigator and its screens go.
    await t.pumpWidget(h.app(key: const ValueKey('second')));
    await _settle(t);
    expect(h.results, [false]);
    expect(h.errors, isEmpty);

    await _call(t);
    expect(find.byType(RecoverySetupScreen), findsOneWidget,
        reason: 'not turned away by a run that is over');
  });

  testWidgets(
      'screens gone before the first step could start do not leave '
      'the next call turned away', (t) async {
    final h = _Harness();
    await h.start(t, widget: h.app(key: const ValueKey('first')));
    await t.tap(find.byKey(const Key('go')));
    // Gone in the very frame the run would have begun in.
    await t.pumpWidget(h.app(key: const ValueKey('second')));
    await _settle(t);
    expect(h.results, [false]);

    await _call(t);
    expect(find.byType(WhoHearsYouScreen), findsOneWidget);
  });

  testWidgets('a step that throws still lets the next call run', (t) async {
    final h = _Harness()..seen.seen = true;
    var fail = true;
    await h.start(t,
        widget: h.app(overrides: [
          micPermissionProvider.overrideWithValue(() async =>
              fail ? throw StateError('no microphone') : MicPermission.granted),
        ]));
    await h.haveKeys();
    await _call(t);
    expect(h.errors, hasLength(1));
    expect(h.results, isEmpty);

    fail = false;
    await _call(t);
    expect(h.results, [true]);
  });

  testWidgets('the microphone screen fits a small phone at 200% text',
      (t) async {
    for (final refused in [false, true]) {
      t.view
        ..physicalSize = const Size(375, 667)
        ..devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(ProviderScope(
        child: MaterialApp(
          theme: LumenTheme.light(),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
                textScaler: const TextScaler.linear(2),
                disableAnimations: true),
            child: child!,
          ),
          home: MicrophoneScreen(key: ValueKey(refused), refused: refused),
        ),
      ));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      for (final label in refused
          ? ['Back to home']
          : ['Turn on the microphone', 'Not now']) {
        await t.ensureVisible(find.text(label));
        await t.pump();
        expect(find.text(label).hitTestable(), findsOneWidget);
      }
    }
  });
}
