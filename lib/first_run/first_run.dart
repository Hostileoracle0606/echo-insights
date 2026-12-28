import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../env.dart';
import '../logic/turn_state.dart';
import '../providers/journal_provider.dart'
    show extractorVersion, turnJournalServiceProvider;
import '../providers/supabase_provider.dart';
import '../services/notebook_commit_service.dart';
import 'first_run_store.dart';

/// What Lumen wrote down after a first conversation.
@immutable
class FirstCard {
  const FirstCard(
      {required this.title, required this.summary, required this.question});

  final String title;
  final String summary;

  /// What Lumen might ask next time.
  final String question;
}

/// How long a finished first conversation waits for an account. After that it
/// is deleted the next time Lumen opens.
const firstRunKeptFor = Duration(days: 1);

/// A first conversation held before there is an account. Once it is over it
/// waits in this phone's Keychain, for [firstRunKeptFor], and nothing said is
/// sent anywhere until the person has made an account and its keys are on this
/// phone. The one thing the server knows of
/// them until then is an anonymous Supabase user, which the Gemini token and
/// a payment hang on; the rest of the app treats that user as signed out
/// (see `authProvider`).
class FirstRun {
  FirstRun(this._client, {FirstRunStore? store, String? saved})
      : _store = store {
    _restore(saved);
    _sub = _client?.auth.onAuthStateChange.listen(
      (event) => _sessionChanged(event.session),
      onError: (Object _) {},
    );
    _sessionChanged(_client?.auth.currentSession);
  }

  final SupabaseClient? _client;
  final FirstRunStore? _store;
  StreamSubscription<AuthState>? _sub;
  Future<void> _writes = Future.value();
  DateTime? _endedAt;

  FirstCard? _card;
  FirstCard? get card => _card;

  List<ConversationTurn> _turns = const [];
  List<ConversationTurn> get turns => _turns;

  bool _paid = false;

  /// They paid before making an account: the plan moves to it on sign-in.
  bool get paid => _paid;

  String? _guestToken;

  /// Proof of being the guest who paid, for moving the plan to the account.
  String? get guestToken => _guestToken;

  bool get isGuest => _client?.auth.currentUser?.isAnonymous ?? false;

  /// The conversation is over, and waits for an account.
  void finished(FirstCard card, List<ConversationTurn> turns) {
    _card = card;
    _turns = turns;
    _endedAt = DateTime.now();
    _keep();
  }

  void markPaid() {
    _paid = true;
    _keep();
  }

  void _sessionChanged(Session? session) {
    if (session != null && session.user.isAnonymous) {
      _guestToken = session.accessToken;
    }
  }

  /// Makes the anonymous user the first conversation needs, once.
  Future<void> ensureGuest() async {
    final client = _client;
    if (client == null) throw StateError('Supabase is not configured');
    if (client.auth.currentUser != null) return;
    await client.auth.signInAnonymously();
  }

  /// The plan is the account's now.
  void claimed() {
    _paid = false;
    _guestToken = null;
    _keep();
  }

  /// The conversation is saved, or let go of. A plan that was paid for is
  /// kept until an account has it.
  void clear() {
    _card = null;
    _turns = const [];
    _keep();
  }

  /// Writes what is waiting, or removes it, in the order asked for. Without
  /// it (a failed write) the conversation still lives until the app closes.
  void _keep() {
    final store = _store;
    if (store == null) return;
    final card = _card;
    final value = card == null && !_paid
        ? null
        : jsonEncode({
            'paid': _paid,
            if (card != null) ...{
              'endedAt': _endedAt!.toIso8601String(),
              'card': [card.title, card.summary, card.question],
              'turns': [
                for (final t in _turns)
                  [t.turnId, t.role.name, t.text, t.createdAt],
              ],
            },
          });
    _writes = _writes
        .then((_) => value == null ? store.clear() : store.write(value))
        .catchError((Object error) =>
            debugPrint('First conversation not kept: ${error.runtimeType}'));
  }

  void _restore(String? saved) {
    if (saved == null) return;
    try {
      final json = jsonDecode(saved) as Map<String, dynamic>;
      _paid = json['paid'] == true;
      if (json['card']
          case [
            final String title,
            final String summary,
            final String question,
          ]) {
        final ended = DateTime.parse(json['endedAt'] as String);
        if (DateTime.now().difference(ended) >= firstRunKeptFor) {
          _keep();
          return;
        }
        final turns = [
          for (final [id, role, text, at] in json['turns'] as List)
            ConversationTurn(
              turnId: id as String,
              role: Speaker.values.byName(role as String),
              text: text as String,
              createdAt: at as String,
            ),
        ];
        _endedAt = ended;
        _card = FirstCard(title: title, summary: summary, question: question);
        _turns = turns;
      }
    } catch (_) {
      // Unreadable: it is of no use to anyone.
      _keep();
    }
  }

  void dispose() => unawaited(_sub?.cancel());
}

/// Where a first conversation waits; none unless `main()` gives one.
final firstRunStoreProvider = Provider<FirstRunStore?>((_) => null);

/// What was waiting when Lumen opened, read by `main()`.
final savedFirstRunProvider = Provider<String?>((_) => null);

final firstRunProvider = Provider<FirstRun>((ref) {
  final configured =
      Env.supabaseUrl.isNotEmpty && Env.supabaseAnonKey.isNotEmpty;
  SupabaseClient? client;
  try {
    if (configured) client = ref.read(supabaseClientProvider);
  } catch (_) {
    // Not initialized (tests, tools): there is no guest to be.
  }
  final run = FirstRun(
    client,
    store: ref.read(firstRunStoreProvider),
    saved: ref.read(savedFirstRunProvider),
  );
  ref.onDispose(run.dispose);
  return run;
});

/// Saves the first conversation as the account's first notebook, sealed with
/// its keys, and returns the notebook's id. Call it only once the keys are
/// ready. Trying again after a failure reuses the notebook already made.
class FirstConversationSaver {
  FirstConversationSaver(this._ref);
  final Ref _ref;
  String? _notebookId;

  Future<String> save(FirstRun run) async {
    final id = _notebookId ??=
        (await _ref.read(supabaseServiceProvider).createNotebook())?.id;
    if (id == null) throw StateError('No notebook');
    final store = _ref.read(transcriptStoreProvider);
    final journal = _ref.read(turnJournalServiceProvider);
    final session = NotebookCommitService.newRequestId();
    for (final turn in run.turns) {
      await store.save(id, turn);
      await journal.persistTurn(FinalizedTurn(
        turnId: turn.turnId,
        sessionId: session,
        notebookId: id,
        speaker: turn.role,
        transcript: turn.text,
        transcriptVersion: 1,
        transcriptHash: fnv1a(turn.text),
        extractorVersion: extractorVersion,
        generation: 1,
        // The turn's own id: a second try must not commit it twice.
        commitRequestId: turn.turnId,
        stage: DurableStage.finalRecorded,
        finalizedAt: turn.createdAt,
      ));
    }
    _notebookId = null;
    return id;
  }
}

final firstConversationSaverProvider =
    Provider<FirstConversationSaver>(FirstConversationSaver.new);
