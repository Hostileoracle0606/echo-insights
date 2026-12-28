// The whole first run on a Simulator with nothing behind it: the real screens,
// routes and redirects, with a scripted conversation, a sample payment page and
// an account that lives in memory. Nothing typed here leaves the phone.
// Run: flutter run -t tool/ui_preview_app.dart --dart-define=SCREEN=first-run
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lumen/app.dart';
import 'package:lumen/audio/voice_engine.dart' show MicPermission;
import 'package:lumen/crypto/lumen_crypto.dart';
import 'package:lumen/first_run/billing.dart';
import 'package:lumen/first_run/first_run.dart';
import 'package:lumen/first_run/guest_conversation.dart';
import 'package:lumen/logic/turn_state.dart' show ConversationTurn, Speaker;
import 'package:lumen/models/entity.dart';
import 'package:lumen/models/journal_state.dart';
import 'package:lumen/models/notebook.dart';
import 'package:lumen/models/session_card.dart';
import 'package:lumen/providers/auth_provider.dart';
import 'package:lumen/providers/journal_provider.dart';
import 'package:lumen/providers/key_manager_provider.dart';
import 'package:lumen/providers/key_setup_provider.dart';
import 'package:lumen/providers/privacy_screen_provider.dart';
import 'package:lumen/providers/supabase_provider.dart';
import 'package:lumen/providers/words_pending_provider.dart';
import 'package:lumen/screens/setup/microphone_screen.dart';
import 'package:lumen/security/app_lock.dart';
import 'package:lumen/security/app_lock_provider.dart';
import 'package:lumen/services/account_auth_service.dart';
import 'package:lumen/services/intro_seen_store.dart';
import 'package:lumen/services/key_setup_service.dart';
import 'package:lumen/services/notebook_commit_service.dart';
import 'package:lumen/services/session_card_service.dart';
import 'package:lumen/services/supabase_service.dart';
import 'package:lumen/services/words_pending_store.dart';
import 'package:lumen/theme/lumen_theme.dart';
import 'package:lumen/widgets/lumen_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart'
    show AuthClientOptions, SupabaseClient, User;

const _question = 'What would you like to tell him first?';
const _card = FirstCard(
  title: 'Calling Dad',
  summary: "You've been putting off calling your dad since the move, and "
      'you miss how easy it used to be.',
  question: _question,
);

ConversationTurn _turn(Speaker who, String text) {
  final at = DateTime.now().toUtc().toIso8601String();
  return ConversationTurn(
      turnId: 'sample-${_turnCount++}', role: who, text: text, createdAt: at);
}

int _turnCount = 0;

class FirstRunPreview extends StatefulWidget {
  const FirstRunPreview({super.key});

  @override
  State<FirstRunPreview> createState() => _FirstRunPreviewState();
}

class _FirstRunPreviewState extends State<FirstRunPreview> {
  final _run = _SampleRun();
  final _account = _SampleAccount();
  final _billing = _SampleBilling();
  late final _keys = _sampleKeys(_account);

  late final _container = ProviderContainer(overrides: [
    introSeenProvider.overrideWithValue(IntroSeen(_NoIntroStore())),
    firstRunProvider.overrideWithValue(_run),
    guestConversationProvider.overrideWith((_) => _ScriptedTalk(_run)),
    micPermissionProvider.overrideWithValue(() async => MicPermission.granted),
    billingOfferedProvider.overrideWith((_) async => true),
    billingProvider.overrideWithValue(_billing),
    openPaymentPageProvider.overrideWithValue((_) => _pay()),
    // Anything not replaced below asks this, and hears nothing back.
    supabaseClientProvider.overrideWithValue(SupabaseClient(
      'https://preview.invalid',
      'preview',
      authOptions: const AuthClientOptions(autoRefreshToken: false),
      httpClient: MockClient((r) async => http.Response('[]', 200,
          request: r, headers: {'content-type': 'application/json'})),
    )),
    authProvider.overrideWith((_) => _account.users()),
    supabaseServiceProvider.overrideWithValue(_account),
    accountAuthServiceProvider.overrideWithValue(_SampleSignIn(_account)),
    keyManagerProvider.overrideWithValue(_keys.$1),
    keySetupServiceProvider.overrideWithValue(_keys.$2),
    privacyPreferenceStoreProvider.overrideWithValue(_SamplePreferences()),
    wordsPendingStoreProvider.overrideWithValue(_SampleWords()),
    privacyScreenSeenProvider.overrideWith(_Seen.new),
    firstConversationSaverProvider.overrideWithValue(_SampleSaver(_account)),
    journalProvider.overrideWith(() => _SampleJournal(_account)),
    sessionCardServiceProvider.overrideWithValue(_SampleCards()),
    notebookCommitServiceProvider.overrideWithValue(_SampleCommits()),
  ]);

  /// Stands in for Safari: true once it has been opened, as the app expects,
  /// and the app hears that it is in front again when it closes.
  Future<bool> _pay() async {
    final context = _container
        .read(routerProvider)
        .routerDelegate
        .navigatorKey
        .currentContext;
    if (context == null) return false;
    unawaited(Navigator.of(context)
        .push(MaterialPageRoute<void>(
            fullscreenDialog: true,
            builder: (_) => _SamplePayment(onPaid: () => _billing.paid = true)))
        .then((_) => WidgetsBinding.instance
            .handleAppLifecycleStateChanged(AppLifecycleState.resumed)));
    return true;
  }

  @override
  void dispose() {
    _container.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
        container: _container,
        child: Consumer(
          builder: (_, ref, __) => MaterialApp.router(
            debugShowCheckedModeBanner: false,
            theme: LumenTheme.light(),
            routerConfig: ref.watch(routerProvider),
          ),
        ),
      );
}

class _SampleRun extends FirstRun {
  _SampleRun() : super(null);

  @override
  Future<void> ensureGuest() async {}
}

class _SamplePayment extends StatelessWidget {
  const _SamplePayment({required this.onPaid});
  final VoidCallback onPaid;

  @override
  Widget build(BuildContext context) => Scaffold(
        body: LumenPage(
          safeTop: MediaQuery.paddingOf(context).top,
          top: const [],
          middle: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('Sample payment page', style: lumenTitle(context)),
                const SizedBox(height: 12),
                Text(
                    "Stripe's page opens here in Safari. "
                    'Nothing is charged in this preview.',
                    style: lumenText(context)),
              ],
            ),
          ),
          bottom: [
            LumenButton(
              label: 'Pretend to pay',
              onPressed: () {
                onPaid();
                Navigator.of(context).pop();
              },
            ),
            const SizedBox(height: 6),
            LumenLink(
              label: 'Go back without paying',
              onPressed: () => Navigator.of(context).pop(),
            ),
          ],
        ),
      );
}

class _SampleBilling implements BillingService {
  bool paid = false;

  @override
  Future<Plans> plans() async => const {
        PlanKind.yearly: Price(cents: 5999, currency: 'usd'),
        PlanKind.monthly: Price(cents: 999, currency: 'usd'),
      };
  @override
  Future<Uri> checkout(PlanKind plan) async => Uri.parse('about:blank');
  @override
  Future<bool> hasPlan() async => paid;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _NoIntroStore implements IntroSeenStore {
  @override
  Future<IntroProgress> read() async => IntroProgress.none;
  @override
  Future<void> write(IntroProgress progress) async {}
}

/// Any address and password make this account. It has a name of its own, so
/// nothing typed is shown or kept.
class _SampleAccount implements SupabaseService {
  final _changes = StreamController<User?>.broadcast();
  final books = <Notebook>[];
  final turns = <String, List<ConversationTurn>>{};
  User? _user;

  Stream<User?> users() async* {
    yield _user;
    yield* _changes.stream;
  }

  void signIn() {
    _user = User(
      id: 'sample-account',
      appMetadata: const {},
      userMetadata: const {'name': 'Alex'},
      aud: 'authenticated',
      createdAt: DateTime.now().toUtc().toIso8601String(),
    );
    _changes.add(_user);
  }

  @override
  User? get currentUser => _user;
  @override
  Future<bool> signUpWithEmail(String email, String password) async {
    signIn();
    return false;
  }

  @override
  Future<void> signInWithEmail(String email, String password) async => signIn();
  @override
  Future<void> sendPasswordReset(String email) async {}
  @override
  Future<List<Notebook>> listNotebooks() async => [...books];

  Notebook add(String title, [List<ConversationTurn> said = const []]) {
    final now = DateTime.now();
    final book = Notebook(
      id: 'sample-notebook-${books.length + 1}',
      userId: 'sample-account',
      title: title,
      titleSource: 'auto',
      startedAt: now,
      entityCount: said.isEmpty ? 0 : 1,
      createdAt: now,
      updatedAt: now,
    );
    books.insert(0, book);
    turns[book.id] = [...said];
    return book;
  }

  void end(String? id) {
    final at = books.indexWhere((book) => book.id == id);
    if (at < 0) return;
    books[at] = Notebook.fromJson({
      ...books[at].toJson(),
      'ended_at': DateTime.now().toIso8601String(),
    });
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      invocation.memberName == #createNotebook
          ? Future<Notebook?>.value(add('Untitled'))
          : super.noSuchMethod(invocation);
}

class _SampleSignIn implements AccountAuthService {
  _SampleSignIn(this.account);
  final _SampleAccount account;

  @override
  Future<SignInOutcome> signInWithApple() async {
    account.signIn();
    return SignInOutcome.newAccount;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Real keys and a real twelve-word phrase, held in memory.
(KeyManager, KeySetupService) _sampleKeys(_SampleAccount account) {
  final keys = DefaultKeyManager(vault: InMemoryDeviceKeyVault());
  Map<String, dynamic>? bundle;
  return (
    keys,
    KeySetupService(
      keys: keys,
      userId: () => account.currentUser?.id,
      readBundle: () async => bundle,
      rpc: (fn, [p]) async {
        switch (fn) {
          case 'put_key_bundle':
            bundle = {
              'wrapped_master': p!['p_wrapped_master'],
              'kdf': p['p_kdf'],
              'mk_version': p['p_mk_version'],
              'check_ct': p['p_check_ct'],
              'encrypted_at': null,
            };
          case 'enable_account_encryption':
            bundle!['encrypted_at'] = '2026-12-23T00:00:00Z';
            return {'status': 'encrypted'};
          case 'conversation_plaintext_counts':
            return <String, int>{};
        }
        return {'status': 'saved'};
      },
    ),
  );
}

class _SamplePreferences implements PrivacyPreferenceStore {
  final _values = <String, bool>{};
  @override
  Future<bool?> read(String key) async => _values[key];
  @override
  Future<void> write(String key, bool value) async => _values[key] = value;
}

class _SampleWords implements WordsPendingStore {
  final _ids = <String>{};
  @override
  Future<bool> read(String userId) async => _ids.contains(userId);
  @override
  Future<void> write(String userId) async => _ids.add(userId);
  @override
  Future<void> clear(String userId) async => _ids.remove(userId);
  @override
  Future<void> clearAll() async => _ids.clear();
}

class _Seen extends PrivacyScreenSeen {
  @override
  Future<bool> build() async => true;
  @override
  Future<void> markSeen() async {}
}

class _SampleSaver implements FirstConversationSaver {
  _SampleSaver(this.account);
  final _SampleAccount account;

  @override
  Future<String> save(FirstRun run) async {
    // Long enough to be read.
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    return account.add(_card.title, run.turns).id;
  }
}

class _SampleCards implements SessionCardService {
  @override
  Future<SessionCard?> close(String notebookId, {int maxRetries = 2}) async {
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    return SessionCard.fromJson({
      'version': 1,
      'notebookId': notebookId,
      'conversationMode': 'just_talk',
      'sourceRevision': 1,
      'generatedAt': DateTime.now().toUtc().toIso8601String(),
      'title': _card.title,
      'summary': _card.summary,
      'remember': [
        {
          'entityId': 'dad',
          'name': 'Dad',
          'type': 'person',
          'note': "You'd like to call him.",
          'isNew': true,
        },
      ],
      'notes': ["You'd like to call your dad and tell him about the move."],
    });
  }

  @override
  Future<SessionCard?> load(String notebookId) async => null;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _SampleCommits implements NotebookCommitService {
  @override
  Future<NotebookSnapshot?> getNotebookSnapshot(String notebookId) async =>
      NotebookSnapshot(
          notebookId: notebookId, revision: 0, state: JournalState.empty());
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A conversation that answers itself: Lumen opens, the person says one thing,
/// and whatever is typed gets the same gentle reply.
class _SampleJournal extends JournalNotifier {
  _SampleJournal(this.account);
  final _SampleAccount account;
  final _timers = <Timer>[];
  String? _id;
  SessionStatus _now = SessionStatus.idle;
  bool _speaking = false;

  List<ConversationTurn> get _said => account.turns[_id] ?? const [];

  @override
  JournalState build() {
    ref.onDispose(_stop);
    return JournalState.empty();
  }

  void _stop() {
    for (final timer in _timers) {
      timer.cancel();
    }
    _timers.clear();
  }

  void _show() => state = state.copyWith();

  void _say(int seconds, Speaker who, String text) =>
      _timers.add(Timer(Duration(seconds: seconds), () {
        account.turns[_id]?.add(_turn(who, text));
        _speaking = who == Speaker.assistant;
        if (_speaking) {
          _timers.add(Timer(const Duration(seconds: 3), () {
            _speaking = false;
            _show();
          }));
        }
        _show();
      }));

  @override
  SessionStatus get status => _now;
  @override
  String? get activeNotebookId => _id;
  @override
  bool get agentSpeaking => _speaking;
  @override
  bool get withoutMic => false;
  @override
  bool get hasSavedTurns => _said.any((t) => t.role == Speaker.user);
  @override
  List<ConversationTurn> get conversation => _said;
  @override
  List<TranscriptRow> get transcriptRows =>
      [for (final turn in _said) (turn: turn, pending: false)];

  @override
  Future<NotebookTransitionResult> enterNotebook(
    String notebookId, {
    bool autoStart = false,
    bool offTheRecord = false,
    Future<bool> Function()? beforeOpening,
  }) async {
    final pickingUp = ref.read(pickUpThreadProvider) == notebookId;
    ref.read(pickUpThreadProvider.notifier).state = null;
    _id = notebookId;
    final now = DateTime.now();
    state = JournalState.empty().copyWith(entities: {
      if (hasSavedTurns)
        'dad': Entity(
          id: 'dad',
          name: 'Dad',
          type: EntityType.person,
          metadata: const {},
          mentions: 2,
          firstSeen: now,
          lastSeen: now,
        ),
    });
    if (hasSavedTurns && !pickingUp) {
      return const NotebookTransitionResult.success();
    }
    if (beforeOpening != null && !await beforeOpening()) {
      return const NotebookTransitionResult.success();
    }
    _now = SessionStatus.live;
    _say(
        1,
        Speaker.assistant,
        pickingUp
            ? "You're all set. We were talking about your dad. $_question"
            : "Hi, I'm Lumen. What's on your mind today?");
    _say(8, Speaker.user,
        'That I miss him, I think. And that the new place is nice.');
    _say(11, Speaker.assistant,
        'Both of those sound worth saying. Which one feels easier?');
    _show();
    return const NotebookTransitionResult.success();
  }

  @override
  Future<NotebookTransitionResult> startSession() => resumeMic();
  @override
  Future<NotebookTransitionResult> resumeMic() async {
    _now = SessionStatus.live;
    _show();
    return const NotebookTransitionResult.success();
  }

  @override
  Future<void> pauseMic() async {
    if (_now == SessionStatus.live) _now = SessionStatus.paused;
    _show();
  }

  @override
  bool sendTypedTurn(String text) {
    if (text.trim().isEmpty) return false;
    account.turns[_id]?.add(_turn(Speaker.user, text.trim()));
    _say(2, Speaker.assistant, 'Thank you for telling me. What else is there?');
    _show();
    return true;
  }

  @override
  Future<NotebookTransitionResult> leaveNotebookForCard() async {
    _stop();
    final kept = hasSavedTurns;
    kept
        ? account.end(_id)
        : account.books.removeWhere((book) => book.id == _id);
    _now = SessionStatus.idle;
    _speaking = false;
    _id = null;
    return NotebookTransitionResult.success(nothingSaved: !kept);
  }
}

/// Half a minute that stands in for three.
class _ScriptedTalk extends ChangeNotifier implements GuestConversation {
  _ScriptedTalk(this.run);

  static const _script = [
    (Speaker.user, "I keep meaning to call my dad and I don't."),
    (
      Speaker.assistant,
      'It sounds like it matters to you. What gets in the way?'
    ),
    (Speaker.user, "Honestly, I don't know where to start."),
    (Speaker.assistant, 'That makes sense. We can come back to him.'),
  ];

  @override
  final FirstRun run;
  @override
  final List<GuestLine> lines = [];
  @override
  bool get hasMic => true;
  @override
  bool get said => lines.any((l) => l.speaker == Speaker.user);
  @override
  final Duration length = const Duration(seconds: 28);
  Timer? _clock;
  int _ticks = 0;
  GuestPhase _phase = GuestPhase.connecting;

  @override
  GuestPhase get phase => _phase;
  @override
  double get fraction => 1 - _ticks / 280;
  @override
  Duration get left => const Duration(minutes: 3) * fraction;
  @override
  bool get speaking => lines.lastOrNull?.speaker == Speaker.assistant;

  @override
  Future<void> start() async {
    _clock ??= Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (_phase == GuestPhase.connecting) _phase = GuestPhase.talking;
      if (_phase != GuestPhase.talking) return;
      _ticks++;
      final turn = _ticks ~/ 60;
      if (_ticks % 60 == 30 && turn < _script.length) {
        lines.add(GuestLine(_script[turn].$1)..text = _script[turn].$2);
      }
      if (_ticks >= 280) unawaited(finish());
      notifyListeners();
    });
  }

  @override
  void togglePause() {
    _phase =
        _phase == GuestPhase.paused ? GuestPhase.talking : GuestPhase.paused;
    notifyListeners();
  }

  @override
  void type(String text) {
    lines.add(GuestLine(Speaker.user)..text = text);
    notifyListeners();
  }

  @override
  Future<void> finish({bool connected = true}) async {
    if (_phase == GuestPhase.writing || _phase == GuestPhase.done) return;
    _phase = GuestPhase.writing;
    notifyListeners();
    await Future<void>.delayed(const Duration(seconds: 2));
    _clock?.cancel();
    run.finished(_card, [for (final l in lines) _turn(l.speaker, l.text)]);
    _phase = GuestPhase.done;
    notifyListeners();
  }

  @override
  void dispose() {
    _clock?.cancel();
    super.dispose();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
