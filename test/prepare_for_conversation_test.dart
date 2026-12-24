// The one way to get ready for a conversation: who hears you, then the key,
// then the microphone. Each step skips itself once done; stopping at any of
// them starts nothing.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/audio/voice_engine.dart' show MicPermission;
import 'package:lumen/crypto/lumen_crypto.dart';
import 'package:lumen/crypto_ui/key_gate.dart';
import 'package:lumen/crypto_ui/recovery_setup_screen.dart';
import 'package:lumen/providers/auth_provider.dart';
import 'package:lumen/providers/key_manager_provider.dart';
import 'package:lumen/providers/key_setup_provider.dart';
import 'package:lumen/providers/privacy_screen_provider.dart';
import 'package:lumen/providers/supabase_provider.dart';
import 'package:lumen/screens/privacy/who_hears_you_screen.dart';
import 'package:lumen/screens/setup/microphone_screen.dart';
import 'package:lumen/screens/setup/prepare_for_conversation.dart';
import 'package:lumen/security/app_lock.dart' show lockEnabledKey;
import 'package:lumen/security/app_lock_gate.dart';
import 'package:lumen/security/app_lock_provider.dart';
import 'package:lumen/services/key_setup_service.dart';
import 'package:lumen/theme/lumen_theme.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'app_lock_test.dart' show FakeAuthenticator, MemoryStore;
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

  /// While set, the profile read is still on its way.
  Completer<bool>? read;

  /// While set, the answer is the signed-in account's own (a missing one: the
  /// read fails), read again for each account as the real notifier does.
  Map<String, bool>? byAccount;

  @override
  Future<bool> build() async {
    final answers = byAccount;
    if (answers == null) return read?.future ?? seen;
    final account = ref.watch(authProvider).valueOrNull?.id;
    return answers[account] ?? (throw StateError('profile read failed'));
  }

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

User _user(String id) => User(
      id: id,
      appMetadata: const {},
      userMetadata: const {},
      aud: 'authenticated',
      createdAt: '2026-12-18T00:00:00Z',
    );

const _otherUserId = '22222222-2222-2222-2222-222222222222';

/// A key status the test answers, whoever is signed in.
class _Status extends KeyStatusNotifier {
  _Status(this.ask, {this.again});
  final Future<KeyStatus> Function() ask;

  /// The check made after a setup or a restore; ready when not given.
  final Future<KeyStatus?> Function()? again;

  @override
  Future<KeyStatus> build() => ask();

  @override
  Future<KeyStatus?> refresh() async {
    final next = await (again?.call() ?? Future.value(KeyStatus.ready));
    if (next != null) state = AsyncData(next);
    return next;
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

  /// Who is signed in from the start, and every change after that.
  User? signedIn = _user(fakeUserId);
  final auth = StreamController<User?>.broadcast();

  /// The app lock: off unless a test turns it on.
  final lockStore = MemoryStore();
  final authenticator = FakeAuthenticator();
  DateTime clock = DateTime(2026, 12, 21, 9);

  /// Puts the app behind its lock gate, as the real app is.
  bool gated = false;

  /// What each call came to, in the order they ended.
  final results = <bool>[];

  /// The screen each of those was made from, in the same order.
  final endedFrom = <int>[];
  final errors = <Object>[];

  /// Set, the caller says when the person has gone on: [goOn].
  bool saysWhenGone = false;

  /// A test's own answer to "is this run still wanted".
  bool Function()? stillWanted;
  int _screen = 0;

  /// The person goes to another screen; a later call is made from there.
  void goOn() => _screen += 1;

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
                      final from = _screen;
                      try {
                        results.add(await prepareForConversation(context, ref,
                            stillWanted: stillWanted ??
                                (saysWhenGone ? () => from == _screen : null)));
                        endedFrom.add(from);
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
          authProvider.overrideWith((ref) async* {
            yield signedIn;
            yield* auth.stream;
          }),
          privacyScreenSeenProvider.overrideWith(() => seen),
          privacyPreferenceStoreProvider.overrideWithValue(lockStore),
          lockAuthenticatorProvider.overrideWithValue(authenticator),
          lockClockProvider.overrideWithValue(() => clock),
          ...more,
        ],
        child: child,
      );

  Widget _still(BuildContext context, Widget? child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(disableAnimations: true),
        child: gated ? AppLockGate(child: child!) : child!,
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

  Future<void> switchTo(WidgetTester t, User? user) async {
    auth.add(user);
    await _settle(t);
  }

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

/// Away past the grace period and back, with Face ID cancelled: the app lock
/// is shut. Needs a gated harness with the lock on.
Future<void> _comeBackLocked(WidgetTester t, _Harness h) async {
  h.authenticator.passes = false;
  for (final state in [
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
  ]) {
    t.binding.handleAppLifecycleStateChanged(state);
  }
  h.clock = h.clock.add(const Duration(minutes: 10));
  for (final state in [
    AppLifecycleState.hidden,
    AppLifecycleState.inactive,
    AppLifecycleState.resumed,
  ]) {
    t.binding.handleAppLifecycleStateChanged(state);
  }
  await _settle(t);
  expect(find.byKey(const Key('lockScreen')), findsOneWidget);
}

/// Launches behind the app lock, with Face ID cancelled: it stays shut until
/// [_unlock]. Needs a gated harness.
Future<void> _launchLocked(WidgetTester t, _Harness h) async {
  h.lockStore.values[lockEnabledKey] = true;
  h.authenticator.passes = false;
  await h.start(t);
  await _settle(t);
  expect(find.byKey(const Key('lockScreen')), findsOneWidget);
}

/// Asks as the home screen does, by itself: behind the lock no tap arrives.
Future<void> _callBehindLock(WidgetTester t) async {
  t
      .widget<TextButton>(find.byKey(const Key('go'), skipOffstage: false))
      .onPressed!();
  await _settle(t);
}

Future<void> _unlock(WidgetTester t, _Harness h) async {
  h.authenticator.passes = true;
  await _tap(t, find.byKey(const Key('unlockButton')));
}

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
    expect(
        find.text('Only during a conversation, and you can pause the '
            'microphone at any time.'),
        findsOneWidget);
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

  // The status is asked for ahead of the gate, so its patience is here too.
  for (final (failures, ready) in [(2, true), (99, false)]) {
    testWidgets(
        'a phone still locked ${ready ? 'for a moment: waited for' : 'for good: given up on'}',
        (t) async {
      var asks = 0;
      final h = _Harness()
        ..seen.seen = true
        ..mic.permission = 'granted';
      await h.start(t,
          widget: h.app(overrides: [
            keyStatusProvider.overrideWith(() => _Status(() async =>
                ++asks > failures
                    ? KeyStatus.ready
                    : throw KeyManagementException(KeyFailure.deviceLocked))),
          ]));
      await _call(t);
      for (var i = 0; i < 3; i++) {
        await t.pump(const Duration(milliseconds: 500));
        await _settle(t);
      }
      expect(h.results, [ready]);
      expect(find.text(keyCheckFailedMessage),
          ready ? findsNothing : findsOneWidget);
    });
  }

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

  // The account that started is the only one the run may finish for.
  testWidgets('signed out: false, and nothing is shown', (t) async {
    final h = _Harness()..signedIn = null;
    await h.start(t);
    final before = h.pushes.count;
    await _call(t);
    expect(h.results, [false]);
    expect(h.pushes.count, before);
    expect(h.mic.calls, isEmpty);
  });

  testWidgets('another account while who hears you is open: no key step',
      (t) async {
    final h = _Harness();
    await h.start(t);
    await _call(t);
    await h.switchTo(t, _user(_otherUserId));
    await _tap(t, find.byKey(const Key('privacyContinue')));
    expect(h.results, [false]);
    expect(find.byType(RecoverySetupScreen), findsNothing);
    expect(find.byType(MicrophoneScreen), findsNothing);
    expect(h.mic.calls, isEmpty);
  });

  testWidgets('another account while the key step is open: no microphone step',
      (t) async {
    final h = _Harness()..seen.seen = true;
    // Ready once set up, whoever asks: only the account check stops the run.
    await h.start(t,
        widget: h.app(overrides: [
          keyStatusProvider
              .overrideWith(() => _Status(() async => KeyStatus.needsSetup)),
        ]));
    await _call(t);
    expect(find.byType(RecoverySetupScreen), findsOneWidget);
    await h.switchTo(t, _user(_otherUserId));
    await _finishKeySetup(t);
    expect(h.results, [false]);
    expect(find.byType(MicrophoneScreen), findsNothing);
    expect(h.mic.calls, isEmpty);
  });

  for (final (change, to) in [
    ('another account', _user(_otherUserId)),
    ('signing out', null),
  ]) {
    testWidgets('$change while the microphone screen is open: false',
        (t) async {
      final h = _Harness()..seen.seen = true;
      await h.start(t);
      await h.haveKeys();
      await _call(t);
      await h.switchTo(t, to);
      await _tap(t, find.text('Turn on the microphone'));
      expect(h.results, [false]);
      expect(find.byType(MicrophoneScreen), findsNothing);
    });
  }

  testWidgets(
      'allowed in Settings, back behind the app lock: nothing goes on until '
      'the lock is lifted', (t) async {
    final h = _Harness()
      ..seen.seen = true
      ..gated = true
      ..mic.permission = 'denied';
    h.lockStore.values[lockEnabledKey] = true;
    await h.start(t);
    await _settle(t);
    await h.haveKeys();
    await _call(t);
    expect(find.text(_inSettings), findsOneWidget);

    // Away past the grace period, allowed in Settings, and Face ID cancelled.
    h.mic.permission = 'granted';
    await _comeBackLocked(t, h);
    expect(h.results, isEmpty, reason: 'no conversation behind the lock');
    expect(find.byType(MicrophoneScreen, skipOffstage: false), findsOneWidget);

    h.authenticator.passes = true;
    await _tap(t, find.byKey(const Key('unlockButton')));
    expect(h.results, [true]);
    expect(find.byType(MicrophoneScreen), findsNothing);
  });

  for (final (meanwhile, ready) in [
    ('the same account', true),
    ('another account', false),
  ]) {
    testWidgets(
        'microphone allowed and the key status answers behind the app lock, '
        '$meanwhile: nothing until the lock is lifted, then $ready', (t) async {
      final status = Completer<KeyStatus>();
      final h = _Harness()
        ..seen.seen = true
        ..gated = true
        ..mic.permission = 'granted';
      h.lockStore.values[lockEnabledKey] = true;
      await h.start(t,
          widget: h.app(overrides: [
            keyStatusProvider.overrideWith(() => _Status(() => status.future)),
          ]));
      await _settle(t);
      await _call(t);
      await _comeBackLocked(t, h);

      status.complete(KeyStatus.ready);
      await _settle(t);
      expect(h.results, isEmpty, reason: 'no conversation behind the lock');

      if (!ready) await h.switchTo(t, _user(_otherUserId));
      h.authenticator.passes = true;
      await _tap(t, find.byKey(const Key('unlockButton')));
      expect(h.results, [ready]);
    });
  }

  testWidgets(
      'behind the app lock, who hears you is neither shown nor recorded until '
      'it is lifted', (t) async {
    final h = _Harness()..gated = true;
    await _launchLocked(t, h);
    await _callBehindLock(t);
    expect(find.byType(WhoHearsYouScreen, skipOffstage: false), findsNothing);
    expect(h.seen.marked, 0);
    expect(h.results, isEmpty);

    await _unlock(t, h);
    expect(find.byType(WhoHearsYouScreen), findsOneWidget);
    expect(h.seen.marked, 1);
  });

  // The profile read can take a moment, long enough for the app to be left.
  for (final locked in [false, true]) {
    testWidgets(
        'who hears you, answered ${locked ? 'behind a shut lock' : 'with the app in the background'}'
        ': neither shown nor recorded until it is back', (t) async {
      final read = Completer<bool>();
      final h = _Harness()
        ..gated = true
        ..seen.read = read;
      h.lockStore.values[lockEnabledKey] = true;
      await h.start(t);
      await _settle(t);
      await _call(t);

      if (locked) {
        await _comeBackLocked(t, h);
      } else {
        for (final state in [
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.paused,
        ]) {
          t.binding.handleAppLifecycleStateChanged(state);
        }
      }
      read.complete(false);
      await _settle(t);
      expect(h.seen.marked, 0);
      expect(find.byType(WhoHearsYouScreen, skipOffstage: false), findsNothing);
      expect(h.results, isEmpty);

      if (locked) {
        await _unlock(t, h);
      } else {
        for (final state in [
          AppLifecycleState.hidden,
          AppLifecycleState.inactive,
          AppLifecycleState.resumed,
        ]) {
          t.binding.handleAppLifecycleStateChanged(state);
        }
        await _settle(t);
      }
      expect(find.byType(WhoHearsYouScreen), findsOneWidget);
      expect(h.seen.marked, 1);
    });
  }

  testWidgets('another account by the time the lock is lifted: nothing shows',
      (t) async {
    final h = _Harness()..gated = true;
    await _launchLocked(t, h);
    await _callBehindLock(t);
    await h.switchTo(t, _user(_otherUserId));
    await _unlock(t, h);
    expect(h.results, [false]);
    expect(find.byType(WhoHearsYouScreen), findsNothing);
    expect(h.seen.marked, 0);
  });

  testWidgets(
      'screens gone while waiting for the lock: the run is over, and the next '
      'call works', (t) async {
    final h = _Harness()..gated = true;
    await _launchLocked(t, h);
    await _callBehindLock(t);
    expect(h.results, isEmpty);

    await t.pumpWidget(h.app(key: const ValueKey('second')));
    await _settle(t);
    expect(h.results, [false]);
    expect(h.errors, isEmpty);

    await _unlock(t, h);
    await _call(t);
    expect(find.byType(WhoHearsYouScreen), findsOneWidget);
  });

  testWidgets(
      'the key status answers with the app in the background: nothing goes on '
      'until it is back', (t) async {
    final status = Completer<KeyStatus>();
    final h = _Harness()
      ..seen.seen = true
      ..gated = true
      ..mic.permission = 'granted';
    h.lockStore.values[lockEnabledKey] = true;
    await h.start(t,
        widget: h.app(overrides: [
          keyStatusProvider.overrideWith(() => _Status(() => status.future)),
        ]));
    await _settle(t);
    await _call(t);

    // Gone for a moment, too short to lock: only the shield is up.
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      t.binding.handleAppLifecycleStateChanged(state);
    }
    status.complete(KeyStatus.ready);
    await _settle(t);
    expect(h.results, isEmpty, reason: 'no conversation in the background');

    for (final state in [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      t.binding.handleAppLifecycleStateChanged(state);
    }
    await _settle(t);
    expect(find.byKey(const Key('lockScreen')), findsNothing);
    expect(h.results, [true]);
  });

  for (final (first, answer) in [
    ('had seen it', true),
    ('could not be read', null),
  ]) {
    testWidgets(
        'a second account in the same launch, after one that $first: who hears '
        'you comes before the key step', (t) async {
      final h = _Harness()
        ..mic.permission = 'granted'
        ..seen.byAccount = {
          if (answer != null) fakeUserId: answer,
          _otherUserId: false,
        };
      await h.start(t);
      await _call(t);
      await _tap(t, find.byKey(const Key('explainBack')));

      await h.switchTo(t, _user(_otherUserId));
      await _call(t);
      expect(find.byType(WhoHearsYouScreen), findsOneWidget);
      expect(find.byType(RecoverySetupScreen), findsNothing);
    });
  }

  group('gone to another screen', () {
    testWidgets('during the privacy read: nothing shows or is recorded',
        (t) async {
      final read = Completer<bool>();
      final h = _Harness()
        ..saysWhenGone = true
        ..seen.read = read;
      await h.start(t);
      await _call(t);
      h.goOn();
      read.complete(false);
      await _settle(t);
      expect(h.results, [false]);
      expect(find.byType(WhoHearsYouScreen), findsNothing);
      expect(h.seen.marked, 0);
      expect(find.byType(RecoverySetupScreen), findsNothing);
    });

    testWidgets(
        'during the privacy read: a call from there does not wait for '
        'the first', (t) async {
      final read = Completer<bool>();
      final h = _Harness()
        ..saysWhenGone = true
        ..seen.read = read;
      await h.start(t);
      await _call(t);
      h.goOn();
      await _call(t);
      expect(h.endedFrom, [0], reason: 'the first is over, not the second');
      read.complete(false);
      await _settle(t);
      expect(find.byType(WhoHearsYouScreen), findsOneWidget);
      expect(h.seen.marked, 1);
      await _tap(t, find.byKey(const Key('privacyClose')));
      expect(h.endedFrom, [0, 1]);
      expect(h.results, [false, false]);
      expect(find.byType(WhoHearsYouScreen), findsNothing);
    });

    for (final (answer, fails) in [
      ('needing setup', null),
      ('that fails', StateError('offline')),
      (
        'from a locked phone',
        KeyManagementException(KeyFailure.deviceLocked),
      ),
    ]) {
      testWidgets(
          'during the key status, with an answer $answer: no screen, no '
          'message', (t) async {
        final status = Completer<KeyStatus>();
        final h = _Harness()
          ..saysWhenGone = true
          ..seen.seen = true;
        await h.start(t,
            widget: h.app(overrides: [
              keyStatusProvider
                  .overrideWith(() => _Status(() => status.future)),
            ]));
        await _call(t);
        h.goOn();
        fails == null
            ? status.complete(KeyStatus.needsSetup)
            : status.completeError(fails);
        // A locked phone is asked again, after a moment.
        for (var i = 0; i < 3; i++) {
          await t.pump(const Duration(milliseconds: 500));
          await _settle(t);
        }
        expect(h.results, [false]);
        expect(find.byType(RecoverySetupScreen), findsNothing);
        expect(find.text(keyCheckFailedMessage), findsNothing);
        expect(find.byType(MicrophoneScreen), findsNothing);
      });
    }

    testWidgets('during the key status: the next call runs', (t) async {
      final status = Completer<KeyStatus>();
      final h = _Harness()
        ..saysWhenGone = true
        ..seen.seen = true;
      await h.start(t,
          widget: h.app(overrides: [
            keyStatusProvider.overrideWith(() => _Status(() => status.future)),
          ]));
      await _call(t);
      h.goOn();
      await _call(t);
      expect(h.endedFrom, [0]);
      status.complete(KeyStatus.needsSetup);
      await _settle(t);
      expect(find.byType(RecoverySetupScreen), findsOneWidget);
      await _tap(t, find.byKey(const Key('explainBack')));
      expect(h.endedFrom, [0, 1]);
      expect(h.results, [false, false]);
    });

    testWidgets('during the check after a setup: it fails quietly', (t) async {
      final again = Completer<KeyStatus?>();
      final h = _Harness()
        ..saysWhenGone = true
        ..seen.seen = true;
      await h.start(t,
          widget: h.app(overrides: [
            keyStatusProvider.overrideWith(() => _Status(
                () async => KeyStatus.needsSetup,
                again: () => again.future)),
          ]));
      await _call(t);
      await _finishKeySetup(t);
      h.goOn();
      again.complete(null);
      // Not on any frame.
      for (var i = 0; i < 20; i++) {
        await t.pump(const Duration(milliseconds: 16));
        expect(find.text(keyCheckFailedMessage), findsNothing);
      }
      await _settle(t);
      expect(h.results, [false]);
      expect(find.byType(MicrophoneScreen), findsNothing);
    });

    testWidgets(
        'as the key gate answers with nothing to show: what the new screen '
        'says stays', (t) async {
      final status = Completer<KeyStatus>();
      var answered = false;
      var gone = false;
      final h = _Harness()
        ..seen.seen = true
        ..stillWanted = () {
          final wanted = !gone;
          // Gone just after the last look before the gate.
          if (answered) scheduleMicrotask(() => gone = true);
          return wanted;
        };
      await h.start(t,
          widget: h.app(overrides: [
            keyStatusProvider.overrideWith(() => _Status(() => status.future)),
          ]));
      await _call(t);
      ScaffoldMessenger.of(t.element(find.byKey(const Key('go'))))
          .showSnackBar(const SnackBar(content: Text('From the new screen')));
      await t.pumpAndSettle();
      answered = true;
      status.complete(KeyStatus.ready);
      await _settle(t);
      expect(h.results, [false]);
      expect(find.text('From the new screen'), findsOneWidget);
    });

    testWidgets('during the microphone read: no microphone screen', (t) async {
      final permission = Completer<MicPermission>();
      final h = _Harness()
        ..saysWhenGone = true
        ..seen.seen = true;
      await h.start(t,
          widget: h.app(overrides: [
            micPermissionProvider.overrideWithValue(() => permission.future),
          ]));
      await h.haveKeys();
      await _call(t);
      h.goOn();
      permission.complete(MicPermission.notAsked);
      await _settle(t);
      expect(h.results, [false]);
      expect(find.byType(MicrophoneScreen), findsNothing);
    });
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
