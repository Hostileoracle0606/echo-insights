// Setup from home: a new account with no notebooks and no key is guided once
// per launch through getting ready, then into its first notebook. The real
// router, dashboard, key check and journal screen; only the server, the key
// chip, the microphone and the journal's conversation are stand-ins.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:lumen/app.dart';
import 'package:lumen/crypto/lumen_crypto.dart';
import 'package:lumen/crypto_ui/recovery_entry_screen.dart';
import 'package:lumen/crypto_ui/recovery_setup_screen.dart';
import 'package:lumen/models/conversation_mode.dart';
import 'package:lumen/models/journal_state.dart';
import 'package:lumen/models/notebook.dart';
import 'package:lumen/providers/auth_provider.dart';
import 'package:lumen/providers/journal_provider.dart';
import 'package:lumen/providers/key_manager_provider.dart';
import 'package:lumen/providers/key_setup_provider.dart';
import 'package:lumen/providers/notebooks_provider.dart';
import 'package:lumen/providers/privacy_screen_provider.dart';
import 'package:lumen/providers/supabase_provider.dart';
import 'package:lumen/screens/dashboard/dashboard_screen.dart';
import 'package:lumen/screens/journal/journal_screen.dart';
import 'package:lumen/screens/privacy/who_hears_you_screen.dart';
import 'package:lumen/screens/setup/first_setup_prompt.dart';
import 'package:lumen/screens/setup/microphone_screen.dart';
import 'package:lumen/security/app_lock_provider.dart';
import 'package:lumen/services/key_setup_service.dart';
import 'package:lumen/services/supabase_service.dart';
import 'package:lumen/theme/lumen_theme.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'app_lock_test.dart' show FakeAuthenticator, MemoryStore;
import 'support/fake_key_backend.dart';

const _otherUserId = '22222222-2222-2222-2222-222222222222';
const _cantCreate = "Couldn't create a notebook — check your connection.";

User _user(String id, {Map<String, dynamic>? meta}) => User(
      id: id,
      appMetadata: const {},
      userMetadata: meta,
      aud: 'authenticated',
      createdAt: '2026-12-21T00:00:00Z',
    );

Notebook _notebook(String id) {
  final now = DateTime.now();
  return Notebook(
    id: id,
    userId: fakeUserId,
    title: 'Lisbon trip',
    titleSource: 'ai',
    startedAt: now,
    endedAt: now,
    entityCount: 0,
    summary: null,
    createdAt: now,
    updatedAt: now,
  );
}

/// The notebooks on the server.
class _Notebooks extends SupabaseService {
  _Notebooks(super.client);

  final stored = <Notebook>[];
  int created = 0;
  int listed = 0;

  /// While set, the list is still on its way.
  Completer<void>? listGate;
  bool listFails = false;

  /// While set, a new notebook is still being made.
  Completer<void>? createGate;
  bool createFails = false;

  @override
  Future<List<Notebook>> listNotebooks() async {
    listed += 1;
    await listGate?.future;
    if (listFails) throw StateError('offline');
    return [...stored];
  }

  @override
  Future<Notebook?> createNotebook({
    ConversationMode mode = ConversationMode.justTalk,
    Map<String, dynamic> context = const {},
  }) async {
    created += 1;
    await createGate?.future;
    if (createFails) return null;
    final notebook = _notebook('nb-$created');
    stored.add(notebook);
    return notebook;
  }
}

/// A notebook that opens quietly, so the screen's own gate decides whether
/// to start a conversation; nothing real is started.
class _Journal extends JournalNotifier {
  int starts = 0;
  SessionStatus current = SessionStatus.idle;

  @override
  JournalState build() => JournalState.empty();

  @override
  SessionStatus get status => current;

  @override
  Future<NotebookTransitionResult> enterNotebook(
    String notebookId, {
    bool autoStart = false,
    bool offTheRecord = false,
    Future<bool> Function()? beforeOpening,
  }) async {
    return const NotebookTransitionResult.success();
  }

  @override
  Future<NotebookTransitionResult> startSession() async {
    starts += 1;
    current = SessionStatus.live;
    state = state.copyWith();
    return const NotebookTransitionResult.success();
  }

  @override
  Future<void> pauseMic() async {}
}

class _Seen extends PrivacyScreenSeen {
  bool seen = false;

  /// While set, the profile read is still on its way.
  Completer<bool>? read;

  @override
  Future<bool> build() async => read?.future ?? seen;

  @override
  Future<void> markSeen() async {
    seen = true;
    state = const AsyncData(true);
  }
}

/// A key status the test answers when it likes.
class _SlowStatus extends KeyStatusNotifier {
  _SlowStatus(this.answer);
  final Future<KeyStatus> answer;

  @override
  Future<KeyStatus> build() => answer;
}

class _Harness {
  final backend = FakeKeyBackend();
  final keys = FakeKeyManager();
  final seen = _Seen();
  final journal = _Journal();
  late final notebooks = _Notebooks(backend.client);

  /// Who is signed in from the start, and every change after that.
  User signedIn = _user(fakeUserId);
  final auth = StreamController<User?>.broadcast();

  String permission = 'undetermined';

  late ProviderContainer container;

  Future<void> start(WidgetTester t, {List<Override> more = const []}) async {
    t.view
      ..physicalSize = const Size(390, 844)
      ..devicePixelRatio = 1;
    addTearDown(t.view.reset);
    const channel = MethodChannel('lumen/voice_engine');
    final messenger = t.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'requestMicPermission') permission = 'granted';
      return switch (call.method) {
        'micPermission' => permission,
        'requestMicPermission' => true,
        _ => null,
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await launch(t, more: more);
  }

  /// The app from cold: nothing remembered from an earlier launch.
  Future<void> launch(WidgetTester t, {List<Override> more = const []}) async {
    container = ProviderContainer(
      overrides: [
        supabaseClientProvider.overrideWithValue(backend.client),
        supabaseServiceProvider.overrideWithValue(notebooks),
        keyManagerProvider.overrideWithValue(keys),
        authProvider.overrideWith((ref) async* {
          yield signedIn;
          yield* auth.stream;
        }),
        restoredUserIdProvider.overrideWithValue(null),
        appRoutesProvider.overrideWithValue([
          for (final path in ['/auth/login'])
            GoRoute(path: path, builder: (_, __) => const Text('login')),
          GoRoute(
              path: '/dashboard', builder: (_, __) => const DashboardScreen()),
          GoRoute(
            path: '/notebook/:id',
            builder: (_, state) => JournalScreen(
              notebookId: state.pathParameters['id'],
              autoStart: state.uri.queryParameters['start'] == 'true',
            ),
          ),
        ]),
        journalProvider.overrideWith(() => journal),
        privacyScreenSeenProvider.overrideWith(() => seen),
        privacyPreferenceStoreProvider.overrideWithValue(MemoryStore()),
        lockAuthenticatorProvider.overrideWithValue(FakeAuthenticator()),
        ...more,
      ],
    );
    addTearDown(container.dispose);
    await t.pumpWidget(
      UncontrolledProviderScope(
        key: UniqueKey(),
        container: container,
        child: Consumer(
          builder: (_, ref, __) => MaterialApp.router(
            theme: LumenTheme.light(),
            routerConfig: ref.watch(routerProvider),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: child!,
            ),
          ),
        ),
      ),
    );
    await _settle(t);
  }

  String get location => container
      .read(routerProvider)
      .routerDelegate
      .currentConfiguration
      .uri
      .toString();

  bool offered(String account) => container.read(setupOfferedProvider(account));

  Future<void> emit(WidgetTester t, User? user) async {
    auth.add(user);
    await _settle(t);
  }

  /// A key bundle on the server, made by [phone] (this one unless given).
  Future<void> haveBundle([FakeKeyManager? phone]) async {
    final account = await (phone ?? keys).createAccountKeys(fakeUserId);
    final client = backend.client;
    await KeySetupService(
      keys: phone ?? keys,
      rpc: (fn, [p]) => client.rpc(fn, params: p),
      readBundle: () async => null,
      userId: () => fakeUserId,
    ).upload(account);
  }
}

/// The hero's amber period pulses for good, so frames are stepped.
Future<void> _settle(WidgetTester t) async {
  for (var round = 0; round < 2; round++) {
    await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)));
    for (var i = 0; i < 40; i++) {
      await t.pump(const Duration(milliseconds: 16));
    }
  }
}

Future<void> _tap(WidgetTester t, Finder finder) async {
  await t.ensureVisible(finder);
  await t.pump();
  await t.tap(finder);
  await _settle(t);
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

/// Every step from "Who hears you" to the microphone, finished.
Future<void> _finishSetup(WidgetTester t) async {
  await _tap(t, find.byKey(const Key('privacyContinue')));
  await _finishKeySetup(t);
  await _tap(t, find.text('Turn on the microphone'));
}

void _expectNoSetup() {
  expect(find.byType(WhoHearsYouScreen), findsNothing);
  expect(find.byType(RecoverySetupScreen), findsNothing);
  expect(find.byType(MicrophoneScreen), findsNothing);
}

/// Unmounts so the hero's pulse ticker disposes before the test ends.
Future<void> _end(WidgetTester t) => t.pumpWidget(const SizedBox());

void main() {
  testWidgets('no notebooks and no key: setup starts, claimed first, once',
      (t) async {
    final h = _Harness();
    final gate = Completer<bool>();
    h.seen.read = gate;
    await h.start(t);
    // Claimed while nothing shows yet (the privacy read is still out).
    expect(h.offered(fakeUserId), isTrue);
    _expectNoSetup();
    gate.complete(false);
    await _settle(t);
    expect(find.byType(WhoHearsYouScreen), findsOneWidget);
    expect(find.byType(RecoveryEntryScreen), findsNothing);
    await _end(t);
  });

  testWidgets(
      'finishing makes one notebook and starts talking, with nothing more '
      'to get through', (t) async {
    final h = _Harness();
    await h.start(t);
    await _finishSetup(t);

    expect(h.notebooks.created, 1);
    expect(h.location, '/notebook/nb-1?start=true');
    // The journal screen's own gate ran: nothing to show, and the shared
    // path was free to say yes.
    _expectNoSetup();
    expect(h.journal.starts, 1);
    await _end(t);
  });

  for (final step in ['who hears you', 'the key', 'the microphone']) {
    testWidgets('stopping at $step: no notebook, and not asked again',
        (t) async {
      final h = _Harness();
      await h.start(t);
      if (step == 'who hears you') {
        await _tap(t, find.byKey(const Key('privacyClose')));
      } else {
        await _tap(t, find.byKey(const Key('privacyContinue')));
        if (step == 'the key') {
          await _tap(t, find.byKey(const Key('explainBack')));
        } else {
          await _finishKeySetup(t);
          await _tap(t, find.text('Not now'));
        }
      }
      expect(h.notebooks.created, 0);
      expect(h.location, '/dashboard');
      _expectNoSetup();

      // Not on the next auth event, nor on coming back to the home screen.
      await h.emit(t, _user(fakeUserId, meta: {'name': 'Ada'}));
      h.container.read(routerProvider).go('/notebook/elsewhere');
      await _settle(t);
      h.container.read(routerProvider).go('/dashboard');
      await _settle(t);
      _expectNoSetup();
      await _end(t);
    });
  }

  testWidgets('the next launch asks again', (t) async {
    final h = _Harness();
    await h.start(t);
    await _tap(t, find.byKey(const Key('privacyClose')));
    await _end(t);
    await h.launch(t);
    // Who hears you was seen, so the key comes first now.
    expect(find.byType(RecoverySetupScreen), findsOneWidget);
    await _end(t);
  });

  testWidgets('an account with notebooks is left alone', (t) async {
    final h = _Harness()..notebooks.stored.add(_notebook('old'));
    await h.start(t);
    _expectNoSetup();

    // Nor once its last one is deleted: it is not a new account.
    h.notebooks.stored.clear();
    h.container.invalidate(notebooksProvider);
    await _settle(t);
    expect(find.textContaining('Tap New notebook'), findsOneWidget);
    _expectNoSetup();
    await _end(t);
  });

  testWidgets('keys already here: nothing to set up', (t) async {
    final h = _Harness();
    await h.haveBundle();
    await h.start(t);
    _expectNoSetup();
    await _end(t);
  });

  testWidgets('keys made on another phone: the phrase is asked, nothing else',
      (t) async {
    final h = _Harness();
    await h.haveBundle(FakeKeyManager());
    await h.start(t);
    expect(find.byType(RecoveryEntryScreen), findsOneWidget);
    _expectNoSetup();
    await _end(t);
  });

  testWidgets('a failed key check starts nothing', (t) async {
    final h = _Harness()..backend.failBundleRead = true;
    await h.start(t);
    _expectNoSetup();
    expect(h.offered(fakeUserId), isFalse);
    await _end(t);
  });

  testWidgets('a failed notebook load starts nothing', (t) async {
    final h = _Harness()..notebooks.listFails = true;
    await h.start(t);
    expect(find.textContaining("Couldn't load your notebooks"), findsOneWidget);
    _expectNoSetup();
    expect(h.offered(fakeUserId), isFalse);
    await _end(t);
  });

  testWidgets('waits for both the notebooks and the key check', (t) async {
    final h = _Harness();
    final list = Completer<void>();
    final status = Completer<KeyStatus>();
    h.notebooks.listGate = list;
    await h.start(t, more: [
      keyStatusProvider.overrideWith(() => _SlowStatus(status.future)),
    ]);
    expect(h.offered(fakeUserId), isFalse);
    status.complete(KeyStatus.needsSetup);
    await _settle(t);
    expect(h.offered(fakeUserId), isFalse, reason: 'the notebooks are not in');
    list.complete();
    await _settle(t);
    expect(find.byType(WhoHearsYouScreen), findsOneWidget);
    await _end(t);
  });

  testWidgets(
      'a second sign-in event for the same account neither closes setup '
      'nor starts another', (t) async {
    final h = _Harness();
    await h.start(t);
    await _tap(t, find.byKey(const Key('privacyContinue')));
    await _tap(t, find.byKey(const Key('explainContinue')));
    final word = t.widget<Text>(find.byKey(const Key('phraseWord-0'))).data;

    // A new Apple account: the name is saved right after sign-in.
    await h.emit(t, _user(fakeUserId, meta: {'name': 'Ada'}));

    expect(find.byType(RecoverySetupScreen), findsOneWidget);
    expect(t.widget<Text>(find.byKey(const Key('phraseWord-0'))).data, word,
        reason: 'the same twelve words, still on screen');
    await _end(t);
  });

  testWidgets('another account signing in is offered its own', (t) async {
    final h = _Harness()..seen.seen = true;
    await h.start(t);
    await _tap(t, find.byKey(const Key('explainBack')));

    await h.emit(t, null);
    expect(find.text('login'), findsOneWidget);
    h.signedIn = _user(_otherUserId);
    await h.emit(t, h.signedIn);
    expect(find.byType(RecoverySetupScreen), findsOneWidget);
    expect(h.offered(_otherUserId), isTrue);
    await _tap(t, find.byKey(const Key('explainBack')));

    // The first one, back again in the same launch, is not asked twice.
    await h.emit(t, null);
    await h.emit(t, _user(fakeUserId));
    _expectNoSetup();
    await _end(t);
  });

  // Straight from one account to another, with no signed-out home between.
  testWidgets(
      'a direct switch from an account with notebooks: the new one is judged '
      'by its own list, and guided', (t) async {
    final h = _Harness()..notebooks.stored.add(_notebook('old'));
    await h.start(t);
    _expectNoSetup();

    h.notebooks.stored.clear();
    h.signedIn = _user(_otherUserId);
    await h.emit(t, h.signedIn);
    expect(find.byType(WhoHearsYouScreen), findsOneWidget);
    expect(find.text('Lisbon trip', skipOffstage: false), findsNothing);
    await _end(t);
  });

  testWidgets('a direct switch to an account with notebooks: no setup for it',
      (t) async {
    final h = _Harness()..seen.seen = true;
    await h.start(t);
    await _tap(t, find.byKey(const Key('explainBack')));

    h.notebooks.stored.add(_notebook('theirs'));
    h.signedIn = _user(_otherUserId);
    await h.emit(t, h.signedIn);
    _expectNoSetup();
    expect(find.text('Lisbon trip'), findsOneWidget);
    await _end(t);
  });

  testWidgets('a second sign-in event for the same account reads no list again',
      (t) async {
    final h = _Harness()..notebooks.stored.add(_notebook('old'));
    await h.start(t);
    final listed = h.notebooks.listed;
    await h.emit(t, _user(fakeUserId, meta: {'name': 'Ada'}));
    expect(h.notebooks.listed, listed);
    await _end(t);
  });

  testWidgets(
      'New notebook tapped before setup shows: one notebook, and '
      'the conversation gate takes over', (t) async {
    final h = _Harness();
    final gate = Completer<bool>();
    h.seen.read = gate;
    await h.start(t);
    expect(h.offered(fakeUserId), isTrue);

    await t.tap(find.byKey(const Key('newNotebookButton')));
    await t.pump();
    await t.pump(const Duration(milliseconds: 100));
    gate.complete(false);
    await _settle(t);
    expect(h.location, '/notebook/nb-1?start=true');
    expect(find.byType(WhoHearsYouScreen), findsOneWidget,
        reason: 'the notebook was not turned away');

    await _finishSetup(t);
    expect(h.notebooks.created, 1);
    expect(h.journal.starts, 1);
    expect(h.location, '/notebook/nb-1?start=true');
    await _end(t);
  });

  for (final meanwhile in ['a notebook appeared', 'the list cannot be read']) {
    testWidgets('$meanwhile during setup: none is made', (t) async {
      final h = _Harness();
      await h.start(t);
      if (meanwhile == 'a notebook appeared') {
        h.notebooks.stored.add(_notebook('from-elsewhere'));
      } else {
        h.notebooks.listFails = true;
      }
      await _finishSetup(t);
      expect(h.notebooks.created, 0);
      expect(h.location, '/dashboard');
      expect(find.text(_cantCreate),
          h.notebooks.listFails ? findsOneWidget : findsNothing);
      if (!h.notebooks.listFails) {
        expect(find.text('Lisbon trip'), findsOneWidget,
            reason: 'home no longer says there are none');
      }
      await _end(t);
    });
  }

  testWidgets(
      'another account signs in while the words are on screen: no notebook '
      'for either', (t) async {
    final h = _Harness();
    await h.start(t);
    await _tap(t, find.byKey(const Key('privacyContinue')));
    await _tap(t, find.byKey(const Key('explainContinue')));
    expect(find.byKey(const Key('phraseWord-0')), findsOneWidget);

    h.signedIn = _user(_otherUserId);
    await h.emit(t, h.signedIn);
    expect(h.notebooks.created, 0);
    expect(h.location, '/dashboard');
    await _end(t);
  });

  for (final read in ['returns', 'fails']) {
    testWidgets(
        'another account signs in just before the last look $read: no '
        'notebook for either, and nothing said', (t) async {
      final h = _Harness();
      await h.start(t);
      final list = Completer<void>();
      h.notebooks.listGate = list;
      await _finishSetup(t);

      h.notebooks.listFails = read == 'fails';
      h.signedIn = _user(_otherUserId);
      h.auth.add(h.signedIn);
      // The news is in, but no frame has taken the old home screen away.
      await t.idle();
      expect(h.container.read(authProvider).valueOrNull?.id, _otherUserId);
      expect(find.byType(DashboardScreen), findsOneWidget);
      list.complete();
      await t.idle();
      await _settle(t);

      expect(h.notebooks.created, 0);
      expect(find.text(_cantCreate, skipOffstage: false), findsNothing);
      await _end(t);
    });
  }

  testWidgets(
      'the last look fails after New notebook was tapped: nothing is said '
      'of the one being made', (t) async {
    final h = _Harness();
    await h.start(t);
    final list = Completer<void>();
    final made = Completer<void>();
    h.notebooks
      ..listGate = list
      ..createGate = made;
    await _finishSetup(t);

    await t.tap(find.byKey(const Key('newNotebookButton')));
    await _settle(t);
    h.notebooks.listFails = true;
    list.complete();
    await _settle(t);
    expect(find.text(_cantCreate), findsNothing);

    h.notebooks.listFails = false;
    made.complete();
    await _settle(t);
    expect(h.location, '/notebook/nb-1?start=true');
    await _end(t);
  });

  testWidgets(
      'while the first notebook is being made the button is busy, so there '
      'is never a second', (t) async {
    final h = _Harness();
    final made = Completer<void>();
    h.notebooks.createGate = made;
    await h.start(t);
    await _finishSetup(t);

    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await t.tap(find.byKey(const Key('newNotebookButton')));
    await _settle(t);
    expect(h.notebooks.created, 1);

    made.complete();
    await _settle(t);
    expect(h.location, '/notebook/nb-1?start=true');
    await _end(t);
  });

  testWidgets(
      'New notebook tapped while setup looks again: that one is the only '
      'one', (t) async {
    final h = _Harness();
    await h.start(t);
    final list = Completer<void>();
    final made = Completer<void>();
    h.notebooks
      ..listGate = list
      ..createGate = made;
    await _finishSetup(t);
    expect(h.notebooks.created, 0, reason: 'still looking');

    await t.tap(find.byKey(const Key('newNotebookButton')));
    await _settle(t);
    list.complete();
    await _settle(t);
    expect(h.notebooks.created, 1);

    made.complete();
    await _settle(t);
    expect(h.location, '/notebook/nb-1?start=true');
    await _end(t);
  });

  testWidgets('a notebook that cannot be made says so, and home stays',
      (t) async {
    final h = _Harness()..notebooks.createFails = true;
    await h.start(t);
    await _finishSetup(t);
    expect(h.location, '/dashboard');
    expect(find.text(_cantCreate), findsOneWidget);
    expect(find.text('New notebook'), findsOneWidget);
    await _end(t);
  });
}
