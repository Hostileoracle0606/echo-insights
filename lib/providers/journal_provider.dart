import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show AssetBundle, rootBundle;
import 'package:flutter/widgets.dart' show WidgetsBinding;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../audio/audio_output.dart';
import '../audio/pcm_capture.dart';
import '../audio/pcm_player.dart';
import '../audio/standard_opening.dart';
import '../audio/voice_engine.dart';
import '../logic/agenda.dart' as agenda_logic;
import '../env.dart';
import '../logic/fact_records.dart';
import '../logic/memory_correction.dart';
import '../logic/context_materialiser.dart';
import '../logic/context_rebuild_policy.dart';
import '../logic/session_state.dart';
import '../logic/session_topics.dart';
import '../logic/conversation_policy.dart';
import '../logic/echo_gate.dart';
import '../logic/forget_redaction.dart';
import '../services/forget_drops.dart';
import '../services/unfinished_forgets.dart';
export '../services/forget_drops.dart' show ForgetPendingException;
import '../logic/live_session_guard.dart';
import '../logic/live_signal_gate.dart';
import '../logic/next_questions.dart';
import '../logic/opening_choice.dart';
import '../logic/resume_context.dart';
import '../logic/memory_removal.dart';
import '../logic/session_opening_coordinator.dart';
import '../logic/slugify.dart';
import '../logic/transcript_assembler.dart';
import '../logic/turn_effect_queue.dart';
import '../logic/turn_commit.dart';
import '../logic/turn_state.dart';
import '../logic/voice_log.dart';
import '../models/entity.dart';
import '../models/graph_patch.dart';
import '../models/journal_entry.dart';
import '../models/journal_state.dart';
import '../models/recall_activity.dart';
import '../models/session_brief.dart';
import '../models/session_card.dart';
import '../models/upsert_activity.dart';
import '../services/gemini_live_client.dart';
import '../services/key_errors.dart';
import '../services/memory_control_service.dart';
import '../services/sealed_forget_service.dart';
import '../services/notebook_commit_service.dart' as commit_service;
import '../services/notebook_runtime_service.dart';
import '../services/mem0_memory_service.dart';
import '../services/retrieve_memory_service.dart';
import '../services/user_graph_service.dart';
import '../logic/cross_session_memory.dart';
import '../logic/timing_marks.dart';
import 'timing_provider.dart';
import '../services/lumen_unavailable.dart';
import '../services/session_card_service.dart';
import '../services/turn_journal_service.dart';
import 'forget_redactor_provider.dart';
import 'forget_sync_provider.dart';
import 'leaving_notebooks_provider.dart';
import 'opening_prep_provider.dart';
import 'pseudonym_provider.dart';
import 'shared_log_provider.dart';
import '../services/model_inputs.dart' show transcriptSendChars;
import 'quiet_mode_provider.dart';
import 'key_manager_provider.dart'
    show sealedHasPendingProvider, sealedReleasePendingProvider;
import 'supabase_provider.dart';
import 'voice_services_provider.dart';

enum SessionStatus { idle, connecting, live, paused, ending, error }

/// Lumen joining a new notebook as it opens (plan: Flow 2). The page waits
/// behind a loader while [joining]; [failed] offers Retry or opening
/// without voice. [unavailable] does too, when the fault is on Lumen's side
/// rather than the connection's.
enum JoiningPhase { none, joining, failed, unavailable }

/// Whether a commit waits for a Forget's rewrite to finish. One that already
/// has sealed bytes waiting for an answer does not: its retry is what lets the
/// Forget see it answered, and the Forget's second pass rewrites what it sent.
bool shouldHoldCommit(
        {required bool holding, required bool hasPendingSealed}) =>
    holding && !hasPendingSealed;

class NotebookTransitionResult {
  const NotebookTransitionResult._(this.succeeded,
      [this.message, this.nothingSaved = false, this.needsKeys = false]);

  const NotebookTransitionResult.success({bool nothingSaved = false})
      : this._(true, null, nothingSaved);

  const NotebookTransitionResult.failure(String message)
      : this._(false, message);

  /// The notebook is sealed and this phone has no key for the account: the
  /// recovery phrase is needed, not a better connection.
  const NotebookTransitionResult.needsKeys()
      : this._(false, needsKeysMessage, false, true);

  /// Shown when [needsKeys] is not handled by opening the phrase screen.
  static const needsKeysMessage =
      'This notebook is sealed and this phone does not have your key yet. '
      'Enter your recovery phrase to open it.';

  /// True for [NotebookTransitionResult.needsKeys].
  final bool needsKeys;

  final bool succeeded;
  final String? message;

  /// Leaving an off-the-record session that saved nothing (LM-50): there is
  /// no closing card to show.
  final bool nothingSaved;
}

/// Milliseconds to wait for an authoritative transcript after turn completion.
/// Gemini gives no ordering guarantee between the final input transcription and
/// the turn-completion signal, so a completed turn waits briefly rather than
/// finalizing on whatever interim text happened to have arrived.
const int finalizationDeadlineMs = 1500;

/// Bumped whenever the extractor prompt, schema or model changes. Recorded on
/// every finalized turn so a replayed checkpoint is never silently
/// reinterpreted by a different extractor than the one that produced it.
const String extractorVersion = 'gemini/extract_graph/v2';

/// The notebook Lumen speaks first in although it already holds a
/// conversation: the first one, picked up again once there is an account.
final pickUpThreadProvider = StateProvider<String?>((_) => null);

/// Asks Lumen to do that.
const pickUpThreadNote = '[The person has just made an account and is back in '
    'the conversation above. Pick up its thread in one or two short '
    'sentences: name one specific thing they said, then gently ask about it. '
    'Let them know they can also talk about something else. '
    "Don't mention the account.]";

/// Whether a session is actually active (LM-103 catch-up stays off its
/// notebook): connecting, live, paused, or ending (draining its turns), or
/// idle with a turn still extracting/committing. `error` is not live: a
/// leave that failed (offline at session end) leaves the user outside the
/// notebook, and catch-up finishes it on resume. Its turns are keyed (the
/// runtime caches extractions by turn id, commits go through the request
/// ledger), so the notifier retrying the same turns later is safe.
bool sessionIsLive(SessionStatus status, {bool extracting = false}) =>
    switch (status) {
      SessionStatus.connecting ||
      SessionStatus.live ||
      SessionStatus.paused ||
      SessionStatus.ending =>
        true,
      SessionStatus.idle => extracting,
      SessionStatus.error => false,
    };

/// Whether the notifier, in [status], still owns its open notebook's
/// journalled turns (it replays them itself). Not after a failed leave.
bool catchUpOwnsNotebook(SessionStatus status) => status != SessionStatus.error;

/// How long "Removed Priya · Undo" holds a removal before it is sent (LM-29).
const Duration removeUndoWindow = Duration(seconds: 5);

/// How a [JournalNotifier.removeEntity] call ended.
enum RemovalOutcome { removed, undone, failed }

class JournalNotifier extends Notifier<JournalState> {
  GeminiLiveClient? _live;
  MicCapture? _capture;
  // The app-level player (AudioOutput), attached while a session uses it.
  PcmPlayer? _player;
  VoidCallback? _speakingListener;
  final LiveSessionGuard _liveSessionGuard = LiveSessionGuard();
  Future<void> _lifecycleTail = Future<void>.value();
  int _lifecycleIntent = 0;

  /// One fallback per completed turn. User and assistant final transcripts can
  /// both lag provider completion, so a single shared timer is insufficient.
  final Map<String, Timer> _finalizationTimers = {};
  // Agenda input only (buildAgenda's lastUserText) — never cleared per turn,
  // so the UI must not read it. The dock reads the live fields below.
  String _lastTranscript = '';

  // Live, replaceable display text per speaker. Cleared the way the web's
  // use-gemini-live clears userTranscript/agentTranscript, so a finished turn
  // can never reappear as a pending bubble.
  String _liveUserText = '';
  String _liveAgentText = '';
  // Unfinished utterances (still transcribing, or awaiting the provider's
  // authoritative final), snapshotted with the conversation on every event.
  final _inProgress = <ConversationTurn>[];
  // Any finalized turn still waiting on extraction/commit (web: `thinking`).
  bool _extracting = false;
  UpsertActivity? _activity;
  int _activitySeq = 0;
  Timer? _activityTimer;
  static const _activityVisibleMs = 5200;

  /// Shared, platform-free turn rules. Identical to the web app's reducer.
  late final TurnMachine _turnMachine = TurnMachine(
    now: () => DateTime.now().toUtc().toIso8601String(),
    newTurnId: commit_service.NotebookCommitService.newRequestId,
    newRequestId: commit_service.NotebookCommitService.newRequestId,
    extractorVersion: extractorVersion,
  );
  final TranscriptAssembler _assembler = TranscriptAssembler();

  /// Extraction results held against their turn id until the commit succeeds.
  final Map<String, GraphPatch> _lastPatches = {};
  final Map<String, String> _checkpointNotebookByTurnId = {};

  /// Exact merge outputs held across unknown-outcome retries. Reusing the
  /// request id is safe only when the expected revision and change are also
  /// reused byte-for-byte/logically unchanged.
  final Map<String, PreparedTurnCommit> _preparedCommits = {};

  /// Turns whose commit RPC threw once: the next send is a retry (timing).
  final Set<String> _commitRetried = {};

  /// Timing only: when the user last spoke with no reply playing, and
  /// whether a reply's audio has started.
  int? _userSpokeAt;
  bool _timingReplying = false;
  final Set<String> _restoredPreparedCommitIds = {};
  late final TurnEffectQueue _effectQueue = TurnEffectQueue(
    onFailure: (error, stackTrace) {
      vlog('session', 'turn effect failed: $error');
      debugPrintStack(stackTrace: stackTrace);
    },
  );
  String? _restoredNotebookId;

  final _conversation = <ConversationTurn>[];

  // The notebook's saved conversation from earlier sessions (server-side),
  // shown before this run's turns and used as context when continuing.
  final _history = <ConversationTurn>[];
  // Turns already saved (or loaded) for the active notebook.
  final Set<String> _savedTurnIds = {};
  DateTime? _saveRetryAfter;

  // LM-50: the switch went on at some point since this notebook was opened,
  // and which turns were already saved when it opened (a notebook's earlier
  // turns stay in the machine when it is re-entered).
  bool _wentOffRecord = false;
  Set<String> _savedAtOpen = {};

  JoiningPhase _joining = JoiningPhase.none;
  Timer? _joiningTimer;
  JoiningPhase get joining => _joining;

  String? _activeNotebookId;
  SessionStatus _status = SessionStatus.idle;
  DateTime? _sessionStartedAt;
  String? _lastMemoryQuery;
  int _memoryCallsThisTurn = 0;
  int _memoryTurnGeneration = 0;
  bool _memoryUserTurnOpen = false;

  /// Entity ids get_relevant_memory returned this session. Lumen may raise
  /// someone from another notebook, so the graph alone can't say what it
  /// has already brought up (probedThisSession).
  final Set<String> _recalledThisSession = {};

  /// Everything Lumen said this session, by turn id. The live conversation
  /// keeps only its last 16 turns, so a topic raised early would otherwise
  /// drop out of probedThisSession in a long session.
  final Map<String, String> _lumenSaidThisSession = {};

  /// EC-04: what this conversation has open, paused, promised and covered,
  /// built from its finalized turns and saved outside the Live session, so a
  /// rebuilt or reopened session continues instead of starting over.
  SessionState _sessionState = SessionState.empty;
  final Set<String> _sessionStateTurnIds = {};

  /// Whether a stored record may exist for this conversation (saved, or
  /// restored): it is deleted when the conversation ends.
  bool _sessionStateStored = false;

  /// EC-05: estimated tokens of turns not yet counted by the rebuild policy,
  /// and the working set's facts, fetched before a rebuild connects.
  int _unbudgetedTokens = 0;
  List<WorkingFact> _workingFacts = const [];

  /// EC-07: the correction waiting for the user's yes, and when the latest
  /// one was proposed: the disputing turn's own facts are not recorded (the
  /// confirmed correction is the record).
  String? _pendingCorrectionId;
  DateTime? _correctionProposedAt;
  static const _maxMemoryCallsPerTurn = 3;
  // What the last memory lookup brought back (LM-13 / LM-14 read it).
  RecallActivity? _recall;
  int _recallSeq = 0;
  bool _muted = false;
  // Driven by the player's playback clock (audio still queued ahead of the
  // listener), not by chunk arrival: Gemini streams faster than real time,
  // so its turn completes while Lumen is still audibly talking. The 400ms
  // arrival heuristic remains only as the fallback when playback is
  // unavailable.
  bool _agentSpeaking = false;
  Timer? _agentSpeakingTimer;
  static const _agentSpeakingIdleMs = 400;

  // Lumen's assistant turn completed while its audio was still playing; its
  // words stay on the pill until the voice actually stops.
  bool _agentTurnDone = false;

  // The live session's opening handshake: Lumen has the floor from the tap
  // until its greeting has been heard. Null outside a session.
  SessionOpeningCoordinator? _opening;

  // The opening chosen once per new-session start: the clip that plays and
  // the up-front context both follow this one choice. [_openingBrief] is the
  // sign-in brief as it stood at the choice (sent to Gemini even when it
  // did not play, unless 21+ days old). All null when continuing a notebook.
  OpeningChoice? _openingChoice;
  SessionBrief? _openingBrief;
  DateTime? _lastBriefAt;
  StandardOpening? _openingClip;

  // The bundled clips (intro, fallback), each loaded once; and the
  // display-only transcript rows of greetings played in this notebook.
  // Greetings never reach the turn machine: there is nothing to extract.
  final _bundledOpenings = <OpeningChoice, Future<StandardOpening?>>{};
  final _greetingRows = <ConversationTurn>[];
  // The greetings played on the record: saved with the conversation.
  final _recordedGreetings = <ConversationTurn>[];

  // Optimistic-concurrency counter from the last-known server snapshot.
  // Every commit reads this fresh (at the moment it actually runs, not when
  // it was queued) and a committed response updates it — see
  // _enqueueCommit / _commitApplyTurn.
  int _revision = 0;

  // LM-29: ids the user removed from memory (removed or forgotten since
  // launch, plus any removal still inside its undo window). merge() never
  // adds them back. The server keeps only keyed hashes of its suppressions
  // (LM-49) and drops them on commit, so it sends no list.
  final Set<String> _suppressed = {};
  // Ids removed or forgotten since launch, or dropped by the server on a
  // commit, kept across snapshot reloads. Cleared on sign-out.
  Set<String> get _forgottenThisRun => ref.read(forgottenThisRunProvider);
  // LM-63: the names forgotten since launch, redacted from everything the
  // app assembles for Lumen. Cleared on sign-out.
  ForgetRedactor get _redactor => ref.read(forgetRedactorProvider);
  TimingMarks get _timing => ref.read(timingMarksProvider);
  // Someone was forgotten while the session was connecting: it is replaced
  // by a fresh one as soon as it is up.
  bool _reopenOnActivation = false;
  final Map<String, _PendingRemoval> _pendingRemovals = {};
  BackgroundFlush? _backgroundFlush;
  Set<String> get suppressedEntityIds => Set.unmodifiable(_suppressed);

  /// LM-94: the slugs of the names of entities the user removed this run. The
  /// merge checks names, not ids (ids are random now, so a re-created entity
  /// gets a new one). The server used to keep this list and apply it; it
  /// cannot, so it lives here, **in memory only**: a removal made before a
  /// relaunch is not remembered until LM-96/LM-105 store and read the
  /// encrypted list. Forgotten people are different: [_redactor] holds them
  /// on this phone across restarts.
  final Set<String> _removedSlugs = {};

  // LM-130: the user's memory from earlier sessions (get_user_graph), loaded
  // when the session starts and held for it (EarlierMemoryCache). Null when
  // there is none or it could not be read: extraction then sees this
  // notebook alone, as before.
  EarlierMemoryCache get _earlierCache => ref.read(earlierMemoryCacheProvider);

  Set<String> _blockedIds() =>
      {..._suppressed, ..._removedSlugs, ..._forgottenThisRun};

  void _startEarlierLoad(String notebookId) {
    // Only for the open notebook, and never off the record.
    if (notebookId != _activeNotebookId || offTheRecord) return;
    unawaited(() async {
      try {
        // The forgotten list is read first, so a person forgotten in an
        // earlier run (a Forget that has not finished on the server) is left
        // out before anything is held or synced into the name map.
        await _redactor.ensureLoaded();
        await _earlierCache.start(notebookId,
            blocked: _blockedIds, exclude: _forgottenEarlier);
      } catch (_) {
        // Fail open.
      }
    }());
  }

  /// An earlier-session row the forgotten list covers: its id or name slug
  /// is forgotten, its id spells a forgotten name, or its name is one.
  bool _forgottenEarlier(Entity e) =>
      _redactor.hasSlug(e.id) ||
      _redactor.hasSlug(slugify(e.name)) ||
      _redactor.spells(e.id, e.name) ||
      _redactor.redact(e.name).trim() == forgottenStandIn;

  /// [memory] without anyone the forgotten list covers now; the held copy
  /// loses them too.
  EarlierMemory? _filterEarlier(String notebookId, EarlierMemory? memory) {
    if (memory == null || _redactor.isEmpty) return memory;
    final ids = {
      for (final e in memory.entities.values)
        if (_forgottenEarlier(e)) e.id,
    };
    if (ids.isEmpty) return memory;
    _earlierCache.drop(ids);
    return memory.without(ids);
  }

  /// The earlier memory for the turn about to be extracted. A load still
  /// running is waited for only briefly; a failed one is retried after a
  /// back-off, on a later turn.
  Future<EarlierMemory?> _earlierMemoryFor(String notebookId) async {
    if (notebookId != _activeNotebookId || offTheRecord) return null;
    try {
      await _redactor.ensureLoaded();
      return _filterEarlier(
        notebookId,
        await _earlierCache.forTurn(notebookId,
            blocked: _blockedIds, exclude: _forgottenEarlier),
      );
    } catch (_) {
      return null;
    }
  }

  /// Drops [ids] from the held earlier memory, and any earlier-session row
  /// whose name has the slug of one of [names] (the same person under another
  /// id there).
  void _dropEarlier(Set<String> ids, Iterable<String> names) {
    final slugs = {for (final n in names) slugify(n)}..remove('');
    final notebookId = _activeNotebookId;
    final held = notebookId == null ? null : _earlierCache.peek(notebookId);
    _earlierCache.drop({
      ...ids,
      if (held != null)
        for (final e in held.entities.values)
          if (slugs.contains(slugify(e.name))) e.id,
    });
  }

  @visibleForTesting
  Future<EarlierMemory?> earlierMemoryForTest(String notebookId) =>
      _earlierMemoryFor(notebookId);

  /// What this turn's merge may reuse from earlier sessions: forgotten and
  /// removed people left out, names redacted as everywhere else.
  JournalState _earlierKnown(String notebookId) {
    final held = offTheRecord
        ? null
        : _filterEarlier(notebookId, _earlierCache.peek(notebookId));
    if (held == null) return JournalState.empty();
    return _redactor.redactState(
      withEarlierSessions(JournalState.empty(), held, blocked: _blockedIds()),
    );
  }

  SessionStatus get status => _status;

  /// The notebook this notifier has open, if any.
  String? get activeNotebookId => _activeNotebookId;

  /// The notebook whose journalled turns this notifier is working on, for
  /// launch-time catch-up (LM-103) to leave alone: the open one, unless
  /// leaving it failed (status `error`, e.g. offline at session end). Then
  /// the user has left and catch-up may finish it on resume.
  String? get catchUpOpenNotebookId =>
      catchUpOwnsNotebook(_status) ? _activeNotebookId : null;

  /// A session is actually on [notebookId]: catch-up runs none of its steps.
  /// See [sessionIsLive].
  bool isNotebookLive(String notebookId) =>
      _activeNotebookId == notebookId &&
      sessionIsLive(_status, extracting: _extracting);
  String get lastTranscript => _lastTranscript;

  /// The opening chosen for this session; null when it continues a
  /// conversation.
  OpeningChoice? get openingChoice => _openingChoice;
  String get liveUserText => _liveUserText;
  String get liveAgentText => _liveAgentText;

  /// The chat pane's rows: finalized turns plus unfinished utterances, in the
  /// order they were spoken. An utterance keeps its slot from first word to
  /// finalization, so nothing vanishes or jumps while Gemini's finals lag.
  List<TranscriptRow> get transcriptRows {
    final current = {for (final turn in _conversation) turn.turnId};
    final rows = <TranscriptRow>[
      for (final turn in _history)
        if (!current.contains(turn.turnId)) (turn: turn, pending: false),
      for (final turn in _greetingRows) (turn: turn, pending: false),
      for (final turn in conversation) (turn: turn, pending: false),
      // Off the record: on screen for this session only.
      for (final turn in _turnMachine.state.offRecord)
        (turn: turn, pending: false),
      for (final turn in inProgress) (turn: turn, pending: true),
    ];
    // List.sort is not guaranteed stable; break ties by original position.
    final indexed = rows.indexed.toList()
      ..sort((a, b) {
        final byTime =
            compareInstants(a.$2.turn.startedAt, b.$2.turn.startedAt);
        return byTime != 0 ? byTime : a.$1.compareTo(b.$1);
      });
    return [for (final (_, row) in indexed) row];
  }

  bool get extracting => _extracting;
  UpsertActivity? get activity => _activity;
  RecallActivity? get recall => _recall;
  List<ConversationTurn> get conversation => List.unmodifiable(_conversation);

  /// LM-50: nothing said from here on is saved, extracted or drafted.
  bool get offTheRecord => _turnMachine.offTheRecord;

  /// A conversation is on, typed, because Lumen may not use the microphone.
  /// It is [SessionStatus.paused] all the while; [resumeMic] looks again.
  bool get withoutMic => _status == SessionStatus.paused && _capture == null;

  /// Something from before the off-the-record switch is saved, and stays.
  bool get hasSavedTurns =>
      _history.isNotEmpty ||
      _conversation.isNotEmpty ||
      state.entries.isNotEmpty;
  List<ConversationTurn> get inProgress => List.unmodifiable(_inProgress);
  bool get muted => _muted;

  /// Lumen's voice reaches the speaker: not muted, and quiet mode (if on)
  /// has headphones or Bluetooth to play into. Otherwise the audio still
  /// runs the playback clock and the words show as text.
  bool get _audible => !_muted && ref.read(quietPlaybackAllowedProvider);
  bool get agentSpeaking => _agentSpeaking;

  /// The user's turn is over and Lumen hasn't started answering: from a
  /// typed send, or [speechEndGraceProvider] after the last of their speech,
  /// until Lumen's first word or sound (or a turn it chose to leave silent).
  bool get awaitingReply => _awaitingReply;
  bool _awaitingReply = false;
  Timer? _speechEndTimer;

  void _setAwaitingReply(bool awaiting) {
    if (!awaiting) {
      _speechEndTimer?.cancel();
      _speechEndTimer = null;
    }
    if (_awaitingReply == awaiting) return;
    _awaitingReply = awaiting;
    _notifyUi();
  }

  /// More of the user's speech arrived: not waiting yet, but if nothing
  /// follows for the grace period (just past Gemini's own end-of-speech
  /// silence), their turn is over.
  void _userStillSpeaking() {
    _setAwaitingReply(false);
    _speechEndTimer = Timer(ref.read(speechEndGraceProvider), () {
      _speechEndTimer = null;
      if (_status == SessionStatus.live && !_agentSpeaking) {
        _setAwaitingReply(true);
      }
    });
  }

  /// Lumen owns the floor: the session is starting and its opening has not
  /// finished playing yet. The dock shows Lumen, never "You", meanwhile —
  /// user audio is not accepted until this clears.
  bool get openingInProgress {
    final opening = _opening;
    // Continuing a conversation, the user has the floor from the tap (the
    // mic records while Lumen connects).
    if (_status == SessionStatus.connecting) {
      return !(opening?.acceptsUserAudio ?? false);
    }
    return opening?.inProgress ?? false;
  }

  int get revision => _revision;

  @override
  JournalState build() {
    // Headphones pulled out in quiet mode: what is queued must not play on
    // the speaker.
    ref.listen(quietPlaybackAllowedProvider, (_, allowed) {
      if (!allowed) unawaited(_player?.flush());
    });
    ref.onDispose(() {
      _liveSessionGuard.invalidate();
      for (final timer in _finalizationTimers.values) {
        timer.cancel();
      }
      _finalizationTimers.clear();
      _agentSpeakingTimer?.cancel();
      _activityTimer?.cancel();
      _joiningTimer?.cancel();
      // A removal the user did not undo is never dropped: send what is left.
      for (final entry in _pendingRemovals.entries) {
        entry.value.timer.cancel();
        unawaited(entry.value.service.removeEntity(entry.key));
      }
      _pendingRemovals.clear();
      _syncBackgroundFlush();
      _session?.gate.dispose();
      unawaited(_capture?.stop());
      unawaited(_live?.close());
      final player = _player;
      _detachPlayer();
      if (player != null) unawaited(_releasePlayer(player));
    });
    return JournalState.empty();
  }

  void _setStatus(SessionStatus status) {
    vlog('session', 'status → ${status.name}');
    _status = status;
    _timing.turnActive =
        status == SessionStatus.live || status == SessionStatus.paused;
    _notifyUi();
  }

  /// Off the record (LM-50). On: turns that finalize from now on are kept on
  /// screen only, and card drafting stops. What was saved before stays. Off
  /// again: saving resumes for later turns; what was said while on stays
  /// unsaved. May be set before a session starts.
  void setOffTheRecord(bool value) {
    if (_turnMachine.offTheRecord == value) return;
    _turnMachine.offTheRecord = value;
    final notebookId = _activeNotebookId;
    if (value) {
      _wentOffRecord = true;
      if (notebookId != null) ref.read(cardDrafterProvider).stop(notebookId);
    } else {
      if (notebookId != null && _status == SessionStatus.live) {
        ref.read(cardDrafterProvider).start(notebookId);
      }
      final session = _session;
      if (session != null &&
          (_status == SessionStatus.live || _status == SessionStatus.paused)) {
        // Gemini still holds what was said. Until it doesn't, a reply could
        // repeat it, and a reply would be saved.
        _turnMachine.holdAssistantOffRecord = true;
        unawaited(_reopenWithSavedContext(session));
      }
    }
    _notifyUi();
  }

  /// Replaces the connection with a new conversation on Gemini's side,
  /// seeded only from what is saved, then lets Lumen's turns be saved again.
  /// If it can't reconnect the session errors, and they stay unsaved.
  Future<void> _reopenWithSavedContext(
    _PreparedLive session, {
    String reason = 'back on the record',
  }) async {
    if (_reconnecting) {
      _reopenAfterReconnect = true;
      return;
    }
    session.live
      ..dropResumption()
      ..holdInput();
    _workingFacts = await _fetchWorkingFacts();
    await _reconnect(
      session,
      reason,
      whilePaused: true,
      fresh: true,
    );
  }

  /// EC-05: current facts for the most recently seen entities. Bounded in
  /// time; a rebuild without facts is still a rebuild.
  Future<List<WorkingFact>> _fetchWorkingFacts() async {
    final ids = (state.entities.values.toList()
          ..sort((a, b) {
            final byTime = b.lastSeen.compareTo(a.lastSeen);
            return byTime != 0 ? byTime : a.id.compareTo(b.id);
          }))
        .take(60)
        .map((entity) => entity.id)
        .toList();
    if (ids.isEmpty) return const [];
    try {
      return await ref
          .read(memoryFactServiceProvider)
          .currentFacts(ids)
          .timeout(const Duration(milliseconds: 800));
    } catch (error) {
      vlog('rebuild', 'working-set facts unavailable: $error');
      return const [];
    }
  }

  /// EC-05: the rebuilt context, from stored state only: continuation,
  /// working set, session state and the last few turns.
  MaterialisedContext _materialisedContext() {
    final latestEntry = state.entries.isEmpty ? null : state.entries.first;
    final active = <String>{
      ..._recalledThisSession,
      ...?latestEntry?.entityIds,
      for (final entity in state.entities.values)
        if (_sessionState.covered.contains(entity.name)) entity.id,
    }..removeWhere((id) => !state.entities.containsKey(id));
    final built = materialiseContext(
      graph: state,
      facts: _workingFacts,
      session: _sessionState.redacted(_redactor.redact),
      recentTurns: resumeContext(
        conversation: _lumenConversation,
        entries: state.entries,
      ),
      activeEntityIds: active,
      planning: _buildGraphSummary(),
      now: DateTime.now(),
    );
    vlog(
        'rebuild',
        'context ~${built.estimatedTokens} tokens, '
            '${built.turns.length} turns');
    return built;
  }

  void toggleMute() {
    _muted = !_muted;
    _notifyUi();
  }

  /// The one place Lumen's speaking state changes. When the voice stops, a
  /// completed assistant turn's words leave the pill, and a finished opening
  /// hands the floor (and the mic) to the user.
  void _setAgentSpeaking(bool speaking) {
    if (_agentSpeaking == speaking) return;
    _agentSpeaking = speaking;
    _echoGate.lumenAudible(speaking, at: DateTime.now());
    if (speaking) _setAwaitingReply(false);
    if (!speaking) {
      if (_agentTurnDone) {
        _agentTurnDone = false;
        _liveAgentText = '';
      }
      if (_opening?.markOpeningHeard() ?? false) {
        vlog('session', 'greeting heard — user turn enabled');
      }
      _scheduleRebuildCheck();
    } else if (_replyAfterRebuild) {
      _replyAfterRebuild = false;
      // The client's reply-latency line just before this is the first turn
      // after a rebuild (EC-10 compares it with normal turns).
      vlog('rebuild', 'first reply after rebuild is playing');
    }
    _notifyUi();
  }

  /// Lumen's voice stopped: once the grace period passes with the floor
  /// still free, rebuild if the policy says the budget is spent.
  void _scheduleRebuildCheck() {
    if (_rebuildPolicy == null) return;
    _rebuildCheckTimer?.cancel();
    _rebuildCheckTimer = Timer(_rebuildCheckDelay, () {
      _rebuildCheckTimer = null;
      final policy = _rebuildPolicy;
      if (policy == null || _session == null) return;
      final reason = policy.check(
        DateTime.now(),
        FloorState(
          // Paused only stops the mic: the connection stays, and typed turns
          // still use it, so its context still needs rebuilding.
          live:
              _status == SessionStatus.live || _status == SessionStatus.paused,
          agentSpeaking: _agentSpeaking,
          // A grace timer still running means the user spoke moments ago.
          userSpeaking: _speechEndTimer != null,
          awaitingReply: _awaitingReply,
          reconnecting: _reconnecting,
          offTheRecord: offTheRecord,
        ),
      );
      if (reason != null) unawaited(_rebuildContext(reason));
    });
  }

  /// Replaces the connection with one seeded from saved context (EC-01),
  /// through the same fresh-reconnect path a Forget uses. Mic audio said
  /// meanwhile is held and sent once the new session is seeded. Logs timing
  /// only, never content.
  Future<void> _rebuildContext(RebuildReason reason) async {
    final session = _session;
    final policy = _rebuildPolicy;
    if (session == null || policy == null || _rebuilding) return;
    final started = DateTime.now();
    final turns = policy.turnsSinceRebuild;
    final age = started.difference(policy.since);
    policy.rebuilt(started);
    _rebuilding = true;
    vlog(
      'rebuild',
      'start reason=${reason.name} turns=$turns age=${age.inSeconds}s',
    );
    try {
      await _reopenWithSavedContext(session, reason: 'context rebuild');
    } finally {
      _rebuilding = false;
    }
    final ok = identical(_session, session) &&
        _status != SessionStatus.error &&
        !_reconnecting;
    _replyAfterRebuild = ok;
    vlog(
      'rebuild',
      '${ok ? 'seeded' : 'did not complete'} in '
          '${DateTime.now().difference(started).inMilliseconds}ms',
    );
    _notifyUi();
  }

  // Fallback when there is no playback clock: talking until ~400ms after the
  // last audio chunk (reset on every chunk), or turn-complete/session-end.
  void _markAgentSpeaking() {
    _setAgentSpeaking(true);
    _agentSpeakingTimer?.cancel();
    _agentSpeakingTimer = Timer(
      const Duration(milliseconds: _agentSpeakingIdleMs),
      () {
        _agentSpeakingTimer = null;
        _setAgentSpeaking(false);
      },
    );
  }

  void _clearAgentSpeaking() {
    _agentSpeakingTimer?.cancel();
    _agentSpeakingTimer = null;
    _setAgentSpeaking(false);
  }

  void _setTranscript(String text) {
    _lastTranscript = text;
    _notifyUi();
  }

  void _notifyUi() {
    state = state.copyWith();
  }

  Future<T> _serializeLifecycle<T>(Future<T> Function() operation) {
    final result = _lifecycleTail.then<T>((_) => operation());
    _lifecycleTail = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace __) {},
    );
    return result;
  }

  bool _isCurrentLiveSession(
    LiveSessionLease lease,
    GeminiLiveClient client,
  ) =>
      _liveSessionGuard.isCurrent(lease) &&
      identical(_live, client) &&
      _activeNotebookId == lease.notebookId;

  /// Feeds one adapter event into the shared turn machine and carries out the
  /// effects it asks for. The rules — one durable turn per finalized
  /// transcript, identity-checked async results, ordered replay after a
  /// conflict, one reused request id per turn — live in lib/logic/turn_state.dart
  /// and are the same rules the web app runs.
  void _dispatchTurn(TurnEvent event) {
    final effects = _turnMachine.dispatch(event);
    _trackLiveText(event);
    final durableEffects = <TurnEffect>[];
    for (final effect in effects) {
      if (effect is FlushPlayback) {
        // Interruption is latency-sensitive. Invalidate the current playback
        // source immediately instead of waiting behind extraction or commits.
        unawaited(_flushPlayback());
      } else if (effect is ScheduleFinalizationDeadline) {
        // Start the provider-ordering grace period immediately. Durable work
        // may already be queued and must not delay a transcript deadline.
        _scheduleFinalizationDeadline(effect);
      } else {
        durableEffects.add(effect);
      }
    }
    if (durableEffects.isNotEmpty) {
      _effectQueue.enqueue(() => _performEffects(durableEffects));
    }
    final latest = _turnMachine.state;
    _conversation
      ..clear()
      ..addAll(latest.conversation);
    if (_sessionStartedAt != null) {
      var stateChanged = false;
      for (final turn in _conversation) {
        if (_savedAtOpen.contains(turn.turnId)) continue;
        if (turn.role == Speaker.assistant) {
          _lumenSaidThisSession[turn.turnId] = turn.text;
        }
        if (_sessionStateTurnIds.add(turn.turnId)) {
          // EC-05: what the turn added to the window, if Gemini doesn't say.
          // Spoken audio costs ~25 tokens a second, far more than its text.
          _unbudgetedTokens += estimateTokens(turn.text) *
              (turn.input == TurnInput.voice ? 7 : 1);
          _sessionState = _sessionState.observe(
            speaker: turn.role,
            text: _redactor.redact(turn.text),
            known: state.entities.values.map((entity) => entity.name),
          );
          stateChanged = true;
        }
      }
      if (stateChanged) _saveSessionState();
    }
    _saveNewTurns(latest.notebookId);
    _inProgress
      ..clear()
      ..addAll(_turnMachine.inProgress);
    _extracting = latest.pending.isNotEmpty;
    _notifyUi();
  }

  /// EC-04: saves the session state record. Never off the record; a failed
  /// save is logged and the next turn saves again.
  void _saveSessionState() {
    final notebookId = _activeNotebookId;
    if (notebookId == null || offTheRecord) return;
    final snapshot = _sessionState.redacted(_redactor.redact).toJson();
    _sessionStateStored = true;
    unawaited(() async {
      try {
        await ref
            .read(conversationStateServiceProvider)
            .save(notebookId, snapshot);
      } catch (error) {
        vlog('session', 'session state not saved: $error');
      }
    }());
  }

  /// EC-04: a conversation reopened (after a restart, say) picks up its
  /// saved state, unless it already has its own.
  Future<void> _restoreSessionState(String notebookId) async {
    if (offTheRecord) return;
    try {
      final stored =
          await ref.read(conversationStateServiceProvider).load(notebookId);
      if (stored == null || notebookId != _activeNotebookId) return;
      _sessionStateStored = true;
      if (_sessionState.isEmpty) {
        _sessionState =
            SessionState.fromJson(stored).redacted(_redactor.redact);
      }
    } catch (error) {
      vlog('session', 'session state not restored: $error');
    }
  }

  /// Saves each newly finalized turn (both speakers) to the notebook's
  /// server-side transcript, once. A failed save is retried on a later
  /// change, at most every 30 s.
  void _saveNewTurns(String? notebookId) {
    if (notebookId == null || notebookId != _activeNotebookId) return;
    // Lumen's greeting alone is not a conversation: it is saved with the
    // first words after it, so a notebook nobody spoke in stays empty.
    if (!hasSavedTurns) return;
    final retryAfter = _saveRetryAfter;
    if (retryAfter != null && DateTime.now().isBefore(retryAfter)) return;
    for (final turn in [..._recordedGreetings, ..._conversation]) {
      if (!_savedTurnIds.add(turn.turnId)) continue;
      unawaited(_saveTurn(notebookId, turn));
    }
  }

  Future<void> _saveTurn(String notebookId, ConversationTurn turn) async {
    _warmSwap([turn.text]);
    try {
      // Names of people forgotten (two or more words) are not saved back into
      // the words stored for the user (LM-86).
      final stored = _redactor.isEmpty
          ? turn
          : ConversationTurn(
              turnId: turn.turnId,
              role: turn.role,
              text: _redactor.redactSaved(turn.text),
              createdAt: turn.createdAt,
              startedAt: turn.startedAt,
              input: turn.input,
              contextText: turn.contextText,
            );
      await ref.read(transcriptStoreProvider).save(notebookId, stored);
    } catch (error) {
      vlog('session', 'transcript save failed, will retry: $error');
      if (notebookId == _activeNotebookId) {
        _savedTurnIds.remove(turn.turnId);
        _saveRetryAfter = DateTime.now().add(const Duration(seconds: 30));
      }
    }
  }

  /// LM-56: swaps the names in each turn once, in the background (the map
  /// lives in its own isolate), as the turn is saved or loaded. The closing
  /// card and the brief then join turns already swapped instead of swapping
  /// the whole transcript when the user leaves. Best-effort: a turn missed
  /// here is swapped on its own when it is needed.
  void _warmSwap(Iterable<String> texts) {
    final list = [
      for (final text in texts)
        if (text.trim().isNotEmpty) text,
    ];
    if (list.isEmpty) return;
    unawaited(ref.read(pseudonymServiceProvider).swapTurns(list).then(
          (_) {},
          onError: (Object error) =>
              vlog('session', 'name swap warm-up failed: ${error.runtimeType}'),
        ));
  }

  /// The newest turns the closing card and the brief will send (about
  /// [transcriptSendChars] of text), oldest first: the only saved turns
  /// worth swapping ahead of time.
  static List<String> _recentTexts(List<ConversationTurn> turns) {
    final out = <String>[];
    var total = 0;
    for (var i = turns.length - 1; i >= 0; i--) {
      total += turns[i].text.length;
      if (out.isNotEmpty && total > transcriptSendChars) break;
      out.insert(0, turns[i].text);
    }
    return out;
  }

  /// Earlier turns first, then this run's (without the ones already saved).
  List<ConversationTurn> get _earlierConversation {
    final saved = {for (final turn in _history) turn.turnId};
    return [
      ..._history,
      for (final turn in _conversation)
        if (!saved.contains(turn.turnId)) turn,
    ];
  }

  /// [_earlierConversation] as Lumen may read it (LM-63): the server's
  /// redacted words for saved turns, and this run's forgotten names
  /// redacted. The transcript view keeps the words as they were said.
  List<ConversationTurn> get _lumenConversation => [
        for (final turn in _earlierConversation) _redactor.turnForLumen(turn),
      ];

  /// Since the last conversation ended: this notebook's last turn when it
  /// goes on, otherwise when the account's latest brief was written (as its
  /// last conversation closed). Null when neither is known.
  Duration? _sinceLastTalk({required bool continuing}) {
    final last = continuing
        ? DateTime.tryParse(_earlierConversation.lastOrNull?.createdAt ?? '')
        : _lastBriefAt;
    return last == null ? null : DateTime.now().difference(last);
  }

  bool get _continuesConversation => continuesConversation(
        conversation: _earlierConversation,
        entries: state.entries,
      );

  void _trackLiveText(TurnEvent event) {
    switch (event) {
      case InterimTranscript(speaker: Speaker.user, :final text):
        _liveUserText = text;
      case FinalTranscript(speaker: Speaker.user):
      case TurnCompleted(speaker: Speaker.user):
        _liveUserText = '';
      case InterimTranscript(speaker: Speaker.assistant, :final text):
        _liveAgentText = text;
        _agentTurnDone = false;
      case TurnCompleted(speaker: Speaker.assistant):
        // Keep Lumen's words on the pill until the voice actually stops.
        if (_agentSpeaking) {
          _agentTurnDone = true;
        } else {
          _liveAgentText = '';
        }
      case AssistantInterrupted():
        _liveAgentText = '';
        _agentTurnDone = false;
      case SessionEnded():
        _clearLiveText();
        _recall = null;
      default:
    }
  }

  void _clearLiveText() {
    _liveUserText = '';
    _liveAgentText = '';
    _agentTurnDone = false;
  }

  void _showActivity(UpsertActivity? activity) {
    if (activity == null) return;
    _activity = activity;
    _activityTimer?.cancel();
    _activityTimer = Timer(
      const Duration(milliseconds: _activityVisibleMs),
      () {
        _activityTimer = null;
        _activity = null;
        _notifyUi();
      },
    );
    _notifyUi();
  }

  void _scheduleFinalizationDeadline(ScheduleFinalizationDeadline effect) {
    final key = '${effect.speaker.name}:${effect.turnId}';
    _finalizationTimers.remove(key)?.cancel();
    _finalizationTimers[key] = Timer(
      const Duration(milliseconds: finalizationDeadlineMs),
      () {
        _finalizationTimers.remove(key);
        final generation = effect.transcriptGeneration;
        if (generation != null) {
          _assembler.expirePending(effect.speaker, generation);
        }
        _dispatchTurn(FinalizationDeadline(
          speaker: effect.speaker,
          turnId: effect.turnId,
        ));
      },
    );
  }

  Future<void> _performEffects(List<TurnEffect> effects) async {
    for (final effect in effects) {
      switch (effect) {
        case PersistTurn():
          await _persistTurn(effect.turn);
        case ForgetTurn():
          await _forgetTurn(effect.turnId);
        default:
          await _performEffect(effect);
      }
    }
  }

  Future<void> _performEffect(TurnEffect effect) async {
    switch (effect) {
      case StartDurableExtraction():
        final turn = _turnMachine.state.pending
            .where((t) => t.turnId == effect.key.turnId)
            .firstOrNull;
        if (!extractAssistantTurns && turn?.speaker == Speaker.assistant) {
          vlog('timing', 'extract assistant turn skipped');
          final patch = GraphPatch.empty();
          _lastPatches[effect.key.turnId] = patch;
          _dispatchTurn(DurableExtractionSucceeded(
            key: effect.key,
            payload: patch.toJson(),
          ));
          return;
        }
        await _runDurableExtraction(effect);
      case StartCommit():
        final turn = _turnMachine.state.pending
            .where((t) => t.turnId == effect.turnId)
            .firstOrNull;
        if (turn != null) await _runCommit(turn);
      case ScheduleFinalizationDeadline():
        throw StateError('Transcript deadlines must run on the realtime path');
      case ReloadSnapshot():
        await _reloadSnapshot();
      case FlushPlayback():
        throw StateError('Playback flushes must run on the realtime path');
      case CancelExtraction():
        // Cancellation is a resource optimisation only; the machine's identity
        // check is what decides whether a late result may change anything.
        break;
      case PersistTurn():
      case ForgetTurn():
        throw StateError(
            'Durable journal effects must run through the effect queue');
      case StartProvisionalExtraction():
        break;
    }
  }

  Future<void> _persistTurn(FinalizedTurn turn) async {
    await ref.read(turnJournalServiceProvider).persistTurn(turn);
    _checkpointNotebookByTurnId[turn.turnId] = turn.notebookId;
  }

  Future<void> _forgetTurn(String turnId) async {
    final notebookId =
        _checkpointNotebookByTurnId.remove(turnId) ?? _activeNotebookId;
    if (notebookId == null) return;
    await ref.read(turnJournalServiceProvider).forgetTurn(
          notebookId: notebookId,
          turnId: turnId,
        );
  }

  Future<void> _flushPlayback() async {
    try {
      await _player?.flush();
    } catch (error, stack) {
      vlog('playback', 'flush failed: $error');
      debugPrintStack(stackTrace: stack);
    } finally {
      _clearAgentSpeaking();
    }
  }

  Future<void> _restoreTurnsForNotebook(String notebookId) async {
    if (_restoredNotebookId == notebookId) return;

    try {
      final checkpoints = await ref
          .read(turnJournalServiceProvider)
          .loadCheckpoints(notebookId);
      final turns = checkpoints
          .map((checkpoint) => checkpoint.turn)
          .toList(growable: false);
      _restoredNotebookId = notebookId;
      for (final checkpoint in checkpoints) {
        final turn = checkpoint.turn;
        _checkpointNotebookByTurnId[turn.turnId] = turn.notebookId;
        final prepared = checkpoint.preparedCommit;
        if (prepared != null) {
          _preparedCommits[turn.turnId] = prepared;
          _restoredPreparedCommitIds.add(turn.turnId);
        }
      }

      // Establish notebook identity before Restored drives extraction or
      // commit effects. A later live socket replaces only the session id.
      _dispatchTurn(SessionStarted(
        sessionId:
            'recovery-${commit_service.NotebookCommitService.newRequestId()}',
        notebookId: notebookId,
        revision: _revision,
      ));
      if (turns.isNotEmpty) {
        _dispatchTurn(Restored(turns: turns));
      }
    } catch (error, stack) {
      _restoredNotebookId = null;
      vlog('session', 'turn journal restore failed: $error');
      debugPrintStack(stackTrace: stack);
    }
  }

  Future<void> _runDurableExtraction(StartDurableExtraction effect) async {
    final extractService = ref.read(extractGraphServiceProvider);
    final clock = Stopwatch()..start();
    final extractStart = _timing.now;
    try {
      await _redactor.ensureLoaded();
      // This notebook plus the user's earlier sessions, minus anyone removed
      // or forgotten: what retrieval and the extractor are shown.
      final earlier = await _earlierMemoryFor(effect.key.notebookId);
      // Redacted as _earlierKnown is: retrieval and the extractor see no
      // forgotten name, whoever's row it is in.
      final view = _redactor.redactState(
          withEarlierSessions(state, earlier, blocked: _blockedIds()));
      final retrieval =
          await ref.read(retrieveMemoryServiceProvider).retrieveResult(
                query: _redactor.redact(effect.transcript),
                notebookId: effect.key.notebookId,
                state: view,
              );
      vlog('timing', 'extract retrieve +${clock.elapsedMilliseconds}ms');
      final openFollowUps = state.followUps.where((item) => !item.answered);
      final patch = await extractService.extract(
        notebookId: effect.key.notebookId,
        turnId: effect.key.turnId,
        extractorVersion: extractorVersion,
        text: _redactor.redact(effect.transcript),
        state: view,
        mode: 'granular',
        recentConversation: _conversation
            .map((turn) => (role: turn.role, text: _redactor.redact(turn.text)))
            .toList(growable: false),
        retrievedEntityIds: retrieval.entityIds,
        answeringFollowUp: openFollowUps.isEmpty ? null : openFollowUps.last,
        spokenAt: _spokenAt(effect.key.turnId),
        earlierSessionIds: {
          for (final id in view.entities.keys)
            if (!state.entities.containsKey(id)) id,
        },
      );
      vlog('timing', 'extract model +${clock.elapsedMilliseconds}ms');
      _timing.span('extraction', since: extractStart, fields: {'ok': true});
      _lastPatches[effect.key.turnId] = patch;
      // The checkpoint carries the real result, not a marker: a restart must be
      // able to reuse exactly what the model returned.
      _dispatchTurn(DurableExtractionSucceeded(
        key: effect.key,
        payload: patch.toJson(),
      ));
    } catch (error) {
      vlog('session', 'durable extraction failed: $error');
      _timing.span('extraction', since: extractStart, fields: {'ok': false});
      _dispatchTurn(
          DurableExtractionFailed(key: effect.key, message: '$error'));
    }
  }

  /// When [turnId] was said, in local time (EC-03: relative dates in the
  /// turn are resolved from it). A restored turn keeps its original time.
  DateTime? _spokenAt(String turnId) {
    final turn =
        _turnMachine.state.pending.where((t) => t.turnId == turnId).firstOrNull;
    return turn == null ? null : DateTime.tryParse(turn.finalizedAt)?.toLocal();
  }

  /// EC-07: whether [turn] is the user disputing a fact: a correction was
  /// proposed just after it was said.
  bool _disputesAFact(FinalizedTurn turn) {
    final proposed = _correctionProposedAt;
    final said = DateTime.tryParse(turn.finalizedAt);
    if (proposed == null || said == null || turn.speaker != Speaker.user) {
      return false;
    }
    final gap = proposed.difference(said);
    return gap > const Duration(seconds: -15) &&
        gap < const Duration(seconds: 60);
  }

  /// EC-03: the committed turn's facts, recorded against its real entry.
  /// Best effort: a failure leaves the turn saved without facts (EC-09's
  /// backfill can derive them later), never blocks the conversation.
  void _recordFacts(String notebookId, String entryId, GraphPatch patch) {
    final facts = factRecords(patch,
        state: state, suppressed: {..._suppressed, ..._removedSlugs});
    if (facts.isEmpty) return;
    unawaited(() async {
      try {
        await ref.read(memoryFactServiceProvider).recordFacts(
              notebookId: notebookId,
              entryId: entryId,
              facts: facts,
            );
        vlog('session', 'facts recorded: ${facts.length}');
      } catch (error) {
        vlog('session', 'facts not recorded: $error');
      }
    }());
  }

  // While a Forget rewrites sealed rows no commit may start (it would seal the
  // name again, or race the rewrite). New commits wait here; ones already
  // running are waited for by _quiesceCommits.
  Completer<void>? _commitHold;
  int _commitsInFlight = 0;

  void _releaseCommitHold() {
    final hold = _commitHold;
    _commitHold = null;
    if (hold != null && !hold.isCompleted) hold.complete();
  }

  /// Whether [turn]'s commit already has sealed bytes waiting for an answer
  /// (its first attempt had an unknown outcome). Its retry replays exactly
  /// those bytes, so it is neither held nor re-prepared.
  ///
  /// If that cannot be told (the read failed) this THROWS: callers fail the
  /// send and retry later rather than guess.
  Future<bool> _hasPendingSealed(FinalizedTurn turn) =>
      ref.read(sealedHasPendingProvider)(turn.notebookId, turn.commitRequestId);

  /// Holds new commits and waits until none is running and every turn that was
  /// already sent has been answered (an unanswered sealed change would be
  /// resent, name and all). A retry of such a turn is not held, so this can
  /// finish while online. Throws [ForgetPendingException] if it does not
  /// finish in time (offline): the Forget is then not done.
  Future<void> _quiesceCommits() async {
    _commitHold ??= Completer<void>();
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    Future<bool> unanswered() async {
      for (final turn in _turnMachine.state.pending) {
        if (await _hasPendingSealed(turn)) return true;
      }
      return false;
    }

    while (_commitsInFlight > 0 || await unanswered()) {
      if (DateTime.now().isAfter(deadline)) {
        throw const ForgetPendingException();
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  /// The network-free step: every commit still waiting to be sent that names
  /// her is redacted in memory, the journal copies after. Never throws.
  Future<void> _redactHeldCommits() async {
    try {
      await redactPreparedNaming(
        prepared: _preparedCommits,
        pendingTurns: _turnMachine.state.pending,
        forgotten: _redactor,
        hasPending: ref.read(sealedHasPendingProvider),
        journal: ref.read(turnJournalServiceProvider),
      );
    } catch (error) {
      vlog('session', 'held commits not redacted: ${error.runtimeType}');
    }
  }

  Future<void> _runCommit(FinalizedTurn turn) async {
    final hold = _commitHold;
    // A turn that already has a sealed change waiting is not held: its retry
    // is what lets the Forget see it answered.
    if (hold != null) {
      // If it cannot be told whether bytes wait, do not hold it: the send gate
      // below fails the send and it is retried later.
      var waiting = true;
      try {
        waiting = await _hasPendingSealed(turn);
      } catch (_) {}
      if (shouldHoldCommit(holding: true, hasPendingSealed: waiting)) {
        await hold.future;
      }
    }
    _commitsInFlight += 1;
    try {
      await _runCommitNow(turn);
    } finally {
      _commitsInFlight -= 1;
    }
  }

  Future<void> _runCommitNow(FinalizedTurn turn) async {
    var prepared = _preparedCommits[turn.turnId];
    if (prepared == null) {
      try {
        // Prefer the in-memory typed patch; fall back to the durable checkpoint
        // so a restored turn commits without re-extracting.
        final patch = _lastPatches[turn.turnId] ?? checkpointedPatch(turn);
        if (patch == null) {
          _dispatchTurn(
              CommitRejected(turnId: turn.turnId, code: 'invalidRequest'));
          return;
        }

        // Prepare once. An unknown-outcome retry must reuse this exact envelope
        // instead of merging again against the already-optimistic local state.
        final before = state;
        final known = _earlierKnown(turn.notebookId);
        final result = prepareTurnCommit(
          state: state,
          turn: turn,
          patch: patch,
          expectedRevision: turn.baseRevision ?? _revision,
          suppressed: {..._suppressed, ..._removedSlugs},
          forgotten: _redactor,
          known: known.entities,
          knownRelations: known.relations,
        );
        prepared = result.prepared;
        // Persist the exact network envelope before sending it. If the process
        // dies after the request leaves, recovery must retry identical input
        // with the same request id so the server ledger can replay it safely.
        await ref.read(turnJournalServiceProvider).persistPreparedCommit(
              turn: turn,
              preparedCommit: prepared,
            );
        state = result.next;
        _preparedCommits[turn.turnId] = prepared;
        _showActivity(UpsertActivity.between(
          id: ++_activitySeq,
          prev: before,
          next: result.next,
          entryId: result.prepared.entryId,
        ));
        vlog(
            'session',
            'extract merged: ${state.entities.length} entities, '
                '${state.relations.length} relations');
      } catch (error, stack) {
        // Do not send a commit that cannot be reproduced after a crash.
        vlog('session', 'commit checkpoint failed: $error');
        debugPrintStack(stackTrace: stack);
        return;
      }
    }

    // The send-time gate: whatever path this commit took here, it is checked
    // against the forget list as it is NOW, and never sent naming someone
    // forgotten. One whose sealed bytes already wait replays them unchanged
    // (the finished Forget rewrites what it sent). If it cannot be told
    // whether bytes wait, nothing is sent: the turn is retried later.
    try {
      final safe = await gateForSend(
        prepared: prepared,
        forgotten: _redactor,
        hasPending: ref.read(sealedHasPendingProvider),
        notebookId: turn.notebookId,
        requestId: turn.commitRequestId,
      );
      if (!identical(safe, prepared)) {
        prepared = safe;
        _preparedCommits[turn.turnId] = safe;
        try {
          await ref
              .read(turnJournalServiceProvider)
              .persistPreparedCommit(turn: turn, preparedCommit: safe);
        } catch (error) {
          vlog('session', 'redacted commit not saved: ${error.runtimeType}');
        }
      }
    } catch (error) {
      vlog('session',
          'send held back, cannot tell if bytes wait: ${error.runtimeType}');
      _dispatchTurn(CommitUnknown(turnId: turn.turnId));
      return;
    }

    final commitService = ref.read(notebookCommitServiceProvider);
    commit_service.CommitOutcome outcome;
    final commitStart = _timing.now;
    try {
      final commitClock = Stopwatch()..start();
      outcome = await commitService.commitNotebook(
        notebookId: turn.notebookId,
        expectedRevision: prepared.expectedRevision,
        requestId: turn.commitRequestId,
        change: prepared.change,
      );
      vlog('timing', 'commit +${commitClock.elapsedMilliseconds}ms');
      _timing.span('commit', since: commitStart, fields: {
        'ok': true,
        'retry': _commitRetried.remove(turn.turnId),
      });
    } catch (error) {
      _timing.span('commit', since: commitStart, fields: {
        'ok': false,
        'retry': _commitRetried.contains(turn.turnId),
      });
      if (_timing.enabled) _commitRetried.add(turn.turnId);
      // Unknown outcome: retry the identical request with the same id. The
      // server ledger replays it if it already committed.
      vlog('session', 'commit RPC threw, retrying same requestId: $error');
      _dispatchTurn(CommitUnknown(turnId: turn.turnId));
      return;
    }

    // A send was answered: the connection is back, so a Forget that could not
    // finish is tried again now.
    if (_hasUnfinished && !_forgetInProgress) {
      unawaited(resumeUnfinishedForgets());
    }
    if (outcome is commit_service.CommitCommitted) {
      _revision = outcome.revision;
      final committedEntryId = outcome.entryId;
      final storedPatch = turn.extraction;
      final factPatch = _lastPatches[turn.turnId] ??
          (storedPatch == null ? null : GraphPatch.fromJson(storedPatch));
      // The server dropped these: the device stops showing them, and a
      // relaunch (which has no list of them) can't add them back for long.
      for (final id in outcome.suppressedIds) {
        _suppressed.add(id);
        _forgottenThisRun.add(id);
        state = withoutEntity(state, id);
      }
      // The conversation moved on: keep a draft of its card current, so
      // leaving can show it at once.
      if (!offTheRecord) {
        ref.read(cardDrafterProvider).turnSaved(turn.notebookId);
      }
      if (_restoredPreparedCommitIds.remove(turn.turnId)) {
        // A restored envelope has no corresponding optimistic state in this
        // process. Reload the committed server snapshot instead of attempting
        // to reconcile an entry id that exists only in the previous process.
        final snapshot =
            await commitService.getNotebookSnapshot(turn.notebookId);
        if (snapshot != null) {
          _revision = snapshot.revision;
          state = _adoptSnapshot(snapshot);
        }
      } else {
        _reconcileEntryId(prepared.entryId, outcome.entryId);
      }
      _preparedCommits.remove(turn.turnId);
      _lastPatches.remove(turn.turnId);
      if (factPatch != null &&
          committedEntryId != null &&
          !_disputesAFact(turn)) {
        _recordFacts(turn.notebookId, committedEntryId, factPatch);
      }
      _dispatchTurn(
          CommitCommitted(turnId: turn.turnId, revision: outcome.revision));
      // The server dropped or renamed something (LM-63: an id that spells a
      // forgotten name is stored under another): its graph is the truth.
      if (outcome.suppressedIds.isNotEmpty) await _reloadSnapshot();
      return;
    }
    if (outcome is commit_service.CommitConflict) {
      // A confirmed conflict did not write or create a ledger row. Discard the
      // old envelope; after the snapshot reload, one fresh merge will rebase.
      _preparedCommits.remove(turn.turnId);
      _restoredPreparedCommitIds.remove(turn.turnId);
      _dispatchTurn(CommitConflict(
        turnId: turn.turnId,
        currentRevision: outcome.currentRevision,
      ));
      return;
    }
    if (outcome is commit_service.CommitRejected) {
      vlog('session', 'commit rejected: ${outcome.code}');
      _preparedCommits.remove(turn.turnId);
      _restoredPreparedCommitIds.remove(turn.turnId);
      _lastPatches.remove(turn.turnId);
      _dispatchTurn(CommitRejected(turnId: turn.turnId, code: outcome.code));
    }
  }

  void _reconcileEntryId(String localId, String? realId) {
    if (realId == null || realId == localId) return;
    final entries = state.entries
        .map((entry) => entry.id == localId
            ? JournalEntry(
                id: realId,
                text: entry.text,
                createdAt: entry.createdAt,
                entityIds: entry.entityIds,
                relationIds: entry.relationIds,
              )
            : entry)
        .toList();
    state = state.copyWith(entries: entries);
  }

  Future<void> _reloadSnapshot() async {
    await _reloadSnapshotChecked();
  }

  /// Reads the snapshot again. True when it was read and adopted.
  Future<bool> _reloadSnapshotChecked() async {
    final notebookId = _activeNotebookId;
    if (notebookId == null) return true;
    final started = _timing.now;
    final overlapAtStart = _timing.turnActive;
    var ok = false;
    try {
      final commitService = ref.read(notebookCommitServiceProvider);
      final snapshot = await commitService.getNotebookSnapshot(notebookId);
      ok = true;
      if (snapshot == null) return false;
      _revision = snapshot.revision;
      state = _adoptSnapshot(snapshot);
      // Pending turns now replay over the fresh snapshot in their original
      // order, keeping the request ids they were minted with.
      _dispatchTurn(SnapshotReloaded(revision: snapshot.revision));
      return true;
    } catch (error) {
      vlog('session', 'snapshot reload failed: $error');
      return false;
    } finally {
      _timing.span('snapshot_reload', since: started, fields: {
        'ok': ok,
        'overlap': overlapAtStart || _timing.turnActive,
      });
    }
  }

  // ── LM-29: edit and remove what Lumen keeps ─────────────────────────────

  /// The server's view, with any removal still inside its undo window kept
  /// hidden (the server has not been told yet, so it still has the entity).
  JournalState _adoptSnapshot(commit_service.NotebookSnapshot snapshot) {
    _suppressed
      ..clear()
      ..addAll(_pendingRemovals.keys)
      ..addAll(_forgottenThisRun);
    // A snapshot read before a forget landed still names them (LM-63).
    var next = _redactor.redactState(snapshot.state);
    // And a read that raced a removal, a forget or a commit the server
    // thinned still holds what this run dropped.
    for (final id in {..._pendingRemovals.keys, ..._forgottenThisRun}) {
      if (next.entities.containsKey(id)) next = withoutEntity(next, id);
    }
    // A forget made on another phone: this one's log, held brief and name
    // map are cleaned (throttled; never blocks the adopt). The name map is
    // pruned against the whole account, not this notebook's entities.
    unawaited(runForgetCheck(
      () => ref.read(forgetSyncProvider),
      force: false,
    ));
    return next;
  }

  /// Writes the user's own description for [entityId] in every notebook.
  /// Applied here first; a failed call reloads the server snapshot and
  /// rethrows so the caller can say so.
  Future<void> editEntityDescription(String entityId, String text) async {
    var trimmed = text.trim();
    if (trimmed.isEmpty) return;
    if (trimmed.length > 800) trimmed = trimmed.substring(0, 800);
    final entity = state.entities[entityId];
    if (entity != null) {
      state = state.copyWith(entities: {
        ...state.entities,
        entityId:
            entity.copyWith(description: trimmed, descriptionSource: 'user'),
      });
    }
    try {
      await ref
          .read(memoryControlServiceProvider)
          .editDescription(entityId, trimmed);
    } catch (error) {
      vlog('session', 'edit description failed: $error');
      await _reloadSnapshot();
      rethrow;
    }
  }

  /// Hides [entityId] now and removes it from memory once [removeUndoWindow]
  /// passes without [undoRemove] — or at once if the app goes to the
  /// background, so a removal is never left unsent. Completes when it was
  /// sent, undone, or failed (a failure brings the entity back).
  Future<RemovalOutcome> removeEntity(String entityId) {
    final existing = _pendingRemovals[entityId];
    if (existing != null) return existing.done.future;

    final before = state;
    final pending = _PendingRemoval(
      hidden: HiddenEntity.capture(before, entityId),
      service: ref.read(memoryControlServiceProvider),
      timer: Timer(removeUndoWindow, () => unawaited(_sendRemoval(entityId))),
    );
    _pendingRemovals[entityId] = pending;
    _suppressed.add(entityId);
    final removedName = before.entities[entityId]?.name;
    if (removedName != null) _removedSlugs.add(slugify(removedName));
    state = withoutEntity(before, entityId);
    _syncBackgroundFlush();
    return pending.done.future;
  }

  /// Cancels a removal still inside its undo window. False once it was sent.
  bool undoRemove(String entityId) {
    final pending = _pendingRemovals.remove(entityId);
    if (pending == null) return false;
    pending.timer.cancel();
    _syncBackgroundFlush();
    _suppressed.remove(entityId);
    final undoneName = pending.hidden.entity?.name;
    if (undoneName != null) _removedSlugs.remove(slugify(undoneName));

    state =
        pending.hidden.restoreInto(state, (id) => _pendingRemovals[id]?.hidden);
    pending.done.complete(RemovalOutcome.undone);
    return true;
  }

  /// Forgets [entityId] on the server (LM-49), then drops it here and
  /// reloads the active notebook so the graph, the cards' source and the
  /// suppression all match the server. Throws if the server call fails, with
  /// nothing changed on the device. [name] is the name it was shown under,
  /// for when this notebook doesn't hold it.
  ///
  /// LM-63: from here on Lumen can't bring them up. Their name is redacted
  /// here at once, as the server did (so a failed reload changes nothing),
  /// and a live conversation, which already heard it, is replaced by a new
  /// one seeded only from the redacted context.
  ///
  /// The names a Forget of [entityId] covers and the ids they go by: the given
  /// name, and the same person under another id (the server drops those rows
  /// too). The preview and the forget use this one set, so the count shown is
  /// the count acted on.
  ({Set<String> names, Set<String> ids}) _forgetSet(
      String entityId, String? name) {
    final own = state.entities[entityId]?.name ?? name;
    final slugs = {entityId, if (own != null) slugify(own)};
    final names = {
      if (own != null) own,
      for (final e in state.entities.values)
        if (slugs.contains(e.id) || slugs.contains(slugify(e.name))) e.name,
    };
    final ids = {
      entityId,
      for (final e in state.entities.values)
        if (slugs.contains(e.id) || slugs.contains(slugify(e.name))) e.id,
      for (final n in names) slugify(n),
    };
    return (names: names, ids: ids);
  }

  /// What forgetting [entityId] would remove: the server's counts, plus what
  /// the phone finds in sealed rows (passages, cards, follow-ups, questions,
  /// the brief), which the server cannot see.
  Future<ForgetPreview> previewForget(String entityId, {String? name}) async {
    final server =
        await ref.read(memoryControlServiceProvider).previewForget(entityId);
    final set = _forgetSet(entityId, name);
    final redactor = SealedForgetService.redactorFor(entityId, set.names);
    if (redactor == null) return server;
    final counts = await ref
        .read(sealedForgetProvider)
        .counts(redactor, entityIds: set.ids);
    return server.withSealed(counts);
  }

  bool _hasUnfinished = false;
  bool _forgetInProgress = false;

  /// Finishes every Forget that could not finish before (sealed rewrite, then
  /// the server forget), clearing each marker that succeeds. Never throws. Run
  /// at app start, on coming back to the app and when a send is answered.
  Future<int> resumeUnfinishedForgets() async {
    if (_forgetInProgress) return 0;
    try {
      final store = ref.read(unfinishedForgetsProvider);
      final done = await runUnfinishedForgets(store, (f) async {
        await forgetEntity(f.entityId,
            name: f.names.isEmpty ? null : f.names.first, alsoNames: f.names);
      });
      _hasUnfinished = (await store.list()).isNotEmpty;
      return done;
    } catch (error) {
      vlog('session', 'unfinished forgets not resumed: ${error.runtimeType}');
      return 0;
    }
  }

  /// With [eraseTranscripts], the server also queues an erase of the name
  /// from the user's saved turns and entries (their own words, for good) and
  /// this returns its job id, for [transcriptEraseProvider] to run (R35).
  Future<String?> forgetEntity(String entityId,
      {String? name,
      bool eraseTranscripts = false,
      Iterable<String> alsoNames = const []}) async {
    await _redactor.ensureLoaded();
    final set = _forgetSet(entityId, name);
    final names = {...set.names, ...alsoNames};
    // Written BEFORE anything is done and removed only when the Forget has
    // finished, so being offline, a timeout, a refused call or the app being
    // killed can never leave it half done and forgotten about. It is finished
    // again at the next app start, on coming back to the app, and whenever a
    // send is answered.
    _forgetInProgress = true;
    try {
      await ref
          .read(unfinishedForgetsProvider)
          .add(UnfinishedForget(entityId: entityId, names: names.toList()));
      _hasUnfinished = true;
    } catch (error) {
      vlog('session',
          'unfinished-forget marker not saved: ${error.runtimeType}');
    }
    // Armed first: from here on, nothing this phone merges, seals or sends
    // names them, including a turn that finalizes while the rows below are
    // rewritten.
    _redactor.add(entityId, names);
    // Every id they go by is blocked at once, and they leave the earlier-
    // session memory (LM-130) now, not only when the Forget finishes: a turn
    // extracted or re-prepared during the hold, or after a Forget that could
    // not finish, must not get them back through it, and a load still in
    // flight leaves them out when it lands.
    final aliasIds = {...set.ids, for (final n in names) slugify(n)}
      ..removeWhere((id) => id.isEmpty);
    _forgottenThisRun.addAll({entityId, ...aliasIds});
    _dropEarlier({entityId, ...aliasIds}, names);

    // MVP (LM-86: Forget always edits the transcripts). The saved words are
    // sealed, so the server cannot redact them: the phone does, all or
    // nothing, BEFORE the server forgets, so a failure forgets nothing. A
    // one-word name is not erased (R34).
    final sealedRedactor = SealedForgetService.redactorFor(entityId, names);
    final sealed = ref.read(sealedForgetProvider);
    final wasLive = _status == SessionStatus.live;
    ForgetPreview done;
    try {
      if (sealedRedactor != null) {
        // Nothing may be sent, sealed or half-answered while this runs: the
        // mic pauses, in-flight commits finish, new ones wait, and prepared
        // commits not yet sent have their entry text redacted.
        if (wasLive) await pauseMic();
        await _quiesceCommits();
        // Commits prepared but not sent that name her: the snapshot is read
        // again first (rolling back their optimistic merge) and only then are
        // they dropped, all before the hold is released, so a held turn
        // prepares on the reloaded state. Offline, they are kept, redacted in
        // place, and the Forget says it could not finish.
        await reconcilePreparedForForget(
          prepared: _preparedCommits,
          pendingTurns: _turnMachine.state.pending,
          forgotten: _redactor,
          hasPending: ref.read(sealedHasPendingProvider),
          journal: ref.read(turnJournalServiceProvider),
          reloadSnapshot: _reloadSnapshotChecked,
        );
        // Other notebooks' turns waiting for an answer that name her would be
        // replayed, name and all, by a later catch-up.
        await clearOtherNotebookPending(
          journal: ref.read(turnJournalServiceProvider),
          activeNotebookId: _activeNotebookId,
          forgotten: _redactor,
          hasPending: ref.read(sealedHasPendingProvider),
          release: ref.read(sealedReleasePendingProvider),
        );
        await sealed.run(sealedRedactor, entityIds: set.ids);
      }
      done = await ref
          .read(memoryControlServiceProvider)
          .forgetEntity(entityId, eraseTranscripts: eraseTranscripts);
      if (sealedRedactor != null) {
        // Anything saved while the first pass ran (a turn already in flight,
        // a commit that landed) is found and rewritten now.
        await sealed.run(sealedRedactor, entityIds: set.ids);
      }
    } on ForgetPendingException {
      // Quiesce timed out (or the reload failed): whatever is still waiting to
      // be sent is redacted now, with no network, before the hold lets it go.
      await _redactHeldCommits();
      rethrow;
    } catch (error) {
      // Nothing more could be done (offline, a refused call). The name stays
      // blocked; the caller says so and offers to finish later.
      vlog('session', 'forget not finished: ${error.runtimeType}');
      await _redactHeldCommits();
      throw const ForgetPendingException();
    } finally {
      _forgetInProgress = false;
      _releaseCommitHold();
      if (wasLive && _status == SessionStatus.paused) {
        unawaited(resumeMic());
      }
    }
    // Finished: the marker goes.
    if (_hasUnfinished) {
      try {
        await ref.read(unfinishedForgetsProvider).remove(entityId);
      } catch (error) {
        vlog('session',
            'unfinished-forget marker not cleared: ${error.runtimeType}');
      }
    }
    // This phone cleans up below; remember the marker so the check on resume
    // doesn't repeat it.
    unawaited(ref.read(forgetSyncProvider).acknowledge());
    // A removal still inside its undo window is superseded by this.
    _pendingRemovals.remove(entityId)
      ?..timer.cancel()
      ..done.complete(RemovalOutcome.removed);
    _syncBackgroundFlush();
    // Every id they go by is blocked, so a stale copy of an alias cannot
    // come back through the earlier memory or a merge.
    _forgottenThisRun.addAll({entityId, ...aliasIds});
    _suppressed.addAll({entityId, ...aliasIds});
    _dropEarlier({entityId, ...aliasIds}, names);
    // The on-device name map forgets them too (LM-55).
    unawaited(ref.read(pseudonymServiceProvider).forget(entityId));
    // What Lumen shared may hold their real name (LM-57): all of it goes.
    _forgetSharedLog();
    state = _redactor.redactState(withoutEntity(state, entityId));
    // EC-04: the forgotten name leaves the session state too.
    _sessionState = _sessionState.redacted(_redactor.redact);
    if (_sessionStateStored) _saveSessionState();
    final session = _session;
    if (session != null &&
        (_status == SessionStatus.live || _status == SessionStatus.paused)) {
      // Gemini heard the name. Its replies aren't saved until the new
      // conversation is up (as off the record, LM-50).
      _turnMachine.holdAssistantOffRecord = true;
      unawaited(_reopenWithSavedContext(session, reason: 'forgot someone'));
    } else if (_status == SessionStatus.connecting) {
      // Still connecting: the new conversation starts once this one is up.
      _reopenOnActivation = true;
    }
    // The server may have deleted the brief; the copy held here must not be
    // spoken at the next opening.
    await ref.read(openingPrepProvider).reloadOrDropBrief();
    await _reloadSnapshot();
    return done.eraseJobId;
  }

  /// The open notebook's saved turns again, after the server erased a name
  /// from them, so the transcript shows the words as they are now stored. If
  /// they can't be read, none are kept: a shorter transcript until the
  /// notebook is opened again, not the erased name.
  Future<void> reloadSavedTurns() async {
    final notebookId = _activeNotebookId;
    if (notebookId == null) return;
    final turns = await _loadHistory(notebookId);
    if (notebookId != _activeNotebookId) return;
    _history
      ..clear()
      ..addAll(turns);
    _savedTurnIds.addAll(turns.map((turn) => turn.turnId));
    _notifyUi();
  }

  /// Sends every removal still inside its undo window, now.
  Future<void> flushPendingRemovals() => Future.wait([
        for (final id in _pendingRemovals.keys.toList()) _sendRemoval(id),
      ]);

  Future<void> _sendRemoval(String entityId) async {
    final pending = _pendingRemovals.remove(entityId);
    if (pending == null) return;
    pending.timer.cancel();
    _syncBackgroundFlush();
    try {
      await pending.service.removeEntity(entityId);
      _forgottenThisRun.add(entityId);
      final removedName = pending.hidden.entity?.name;
      _dropEarlier({entityId}, [if (removedName != null) removedName]);
      unawaited(ref.read(pseudonymServiceProvider).forget(entityId));
      _forgetSharedLog();
      pending.done.complete(RemovalOutcome.removed);
    } catch (error) {
      // Not removed on the server, so not suppressed there either: show the
      // entity again rather than pretend it is gone.
      vlog('session', 'remove entity failed: $error');
      _suppressed.remove(entityId);
      final failedName = pending.hidden.entity?.name;
      if (failedName != null) _removedSlugs.remove(slugify(failedName));
      await _reloadSnapshot();
      pending.done.complete(RemovalOutcome.failed);
    }
  }

  /// Clears "What Lumen shared" (LM-57). A clear that fails is retried by
  /// the next launch's sweep; the type is all that is logged.
  void _forgetSharedLog() {
    unawaited(
      ref.read(sharedLogProvider).forgetPerson().catchError((Object error) {
        debugPrint('Clearing the shared log failed: ${error.runtimeType}');
      }),
    );
  }

  void _syncBackgroundFlush() {
    final hook = _backgroundFlush;
    if (_pendingRemovals.isEmpty) {
      if (hook != null) WidgetsBinding.instance.removeObserver(hook);
      _backgroundFlush = null;
    } else if (hook == null) {
      final added = BackgroundFlush(() => unawaited(flushPendingRemovals()));
      WidgetsBinding.instance.addObserver(added);
      _backgroundFlush = added;
    }
  }

  // _enqueueCommit's promise-chaining queue is gone. Ordering is no longer an
  // adapter concern: the turn machine processes one pending turn at a time, in
  // the order the turns were spoken, and does not start the next durable step
  // until the current one resolves. The effect queue tracks every durable
  // adapter operation so shutdown can drain the whole chain to a fixed point.

  // _commitApplyTurn lived here. Commits are now driven by the shared turn
  // machine: it decides when a turn may be written, in what order, and with
  // which request id, and _runCommit performs the write. That removed this
  // method's bespoke "retry once, replacing the optimistic base" recovery in
  // favour of ordered replay over a freshly reloaded snapshot.

  /// The get_questions answer. Read from the graph in memory, so it costs
  /// Lumen's reply no network wait of ours.
  Map<String, dynamic> _nextQuestions() {
    final session = _sessionState.redacted(_redactor.redact);
    return nextQuestions(
      state,
      lastUserText: _redactor.redact(
          _liveUserText.isEmpty ? _lastTranscript : _liveUserText),
      asked: session.asked,
      setAside: session.pausedTopics,
    );
  }

  Map<String, dynamic> _buildGraphSummary() {
    final agenda = agenda_logic.buildAgenda(state,
        lastUserText: _redactor.redact(_lastTranscript));
    final sessionElapsedMin = _sessionStartedAt == null
        ? 0
        : DateTime.now().difference(_sessionStartedAt!).inMinutes;
    return {
      'mode': 'granular',
      'entityCount': agenda.entityCount,
      'relationCount': agenda.relationCount,
      'entities': state.entities.values
          .map(
            (entity) => {
              'name': entity.name,
              'type': entity.type.name,
              'coverage': agenda.thinEntities.contains(entity.name)
                  ? 'thin'
                  : 'developing',
              'mentions': entity.mentions,
              'relationCount': state.relations.values
                  .where(
                    (relation) =>
                        relation.isActive &&
                        (relation.source == entity.id ||
                            relation.target == entity.id),
                  )
                  .length,
              'openQuestions': entity.questions ?? const <String>[],
            },
          )
          .toList(),
      'thinEntities': agenda.thinEntities.take(5).toList(),
      'justMentioned': agenda.justMentioned,
      'uncertainRelations': agenda.uncertainRelations
          .map(
            (relation) => {
              'source': relation.source,
              'label': relation.label,
              'target': relation.target,
              'score': relation.score,
            },
          )
          .toList(),
      'bridgeCandidates':
          agenda.bridgeCandidates.map((pair) => [pair.$1, pair.$2]).toList(),
      'openQuestionsTop': agenda.openQuestions
          .take(5)
          .map(
            (question) => {
              'entity': question.entity,
              'question': question.question,
            },
          )
          .toList(),
      'probedThisSession': probedThisSession(
        lumenSaid: _lumenSaidThisSession.values.map(_redactor.redact),
        known: state.entities.values.map((entity) => entity.name),
        recalledIds: _recalledThisSession,
      ),
      'recentAgentQuestions': recentLines(_conversation
          .where((turn) => turn.role == Speaker.assistant)
          .map((turn) => _redactor.redact(turn.text))
          .where((text) => text.isNotEmpty)),
      // EC-04: what is open, paused, promised and covered right now.
      'sessionState': _sessionState.redacted(_redactor.redact).toSummary(),
      'sessionElapsedMin': sessionElapsedMin,
    };
  }

  /// EC-07: the correction flow. propose stores a pending correction and
  /// returns the read-back sentence the database built; confirm applies it
  /// (only after the user's yes) and rebuilds the context at the next pause,
  /// so the old value leaves Gemini's window; reject records a "no". Off the
  /// record nothing is changed.
  Future<Map<String, dynamic>> _correctMemory(Map<String, dynamic> args) async {
    if (offTheRecord) {
      return const {
        'status': 'off_the_record',
        'say': "I can't change what I remember while we're off the record.",
      };
    }
    final service = ref.read(memoryCorrectionServiceProvider);
    try {
      switch (args['action']) {
        case 'propose':
          final about = args['about'];
          final change = correctionChange(args);
          if (about is! String || about.trim().isEmpty || change == null) {
            return const {
              'status': 'ask',
              'question': 'Ask what exactly was wrong and what it should be.',
            };
          }
          final attribute = args['attribute'];
          _correctionProposedAt = DateTime.now();
          final result = await service.propose(
            about: _redactor.redact(about.trim()),
            attribute: attribute is String ? attribute : null,
            change: change,
          );
          switch (result['status']) {
            case 'pending':
              _pendingCorrectionId = result['correctionId'] as String?;
              return {
                'status': 'read_back',
                'say': result['readBack'],
                'next':
                    'Say this, then wait. Confirm only after a clear yes; reject after a no.',
              };
            case 'ask':
              return {'status': 'ask', 'question': result['question']};
            default:
              return const {
                'status': 'not_found',
                'next':
                    'Nothing to change. Carry on the conversation; do not mention this.',
              };
          }
        case 'confirm':
          final id = _pendingCorrectionId;
          if (id == null) return const {'status': 'nothing_to_confirm'};
          _pendingCorrectionId = null;
          final result = await service.apply(id);
          if (result['status'] != 'applied') {
            return const {
              'status': 'not_applied',
              'say': "That couldn't be changed just now."
            };
          }
          _rebuildPolicy?.request(RebuildReason.correction);
          vlog('session', 'correction applied');
          return const {'status': 'done'};
        case 'reject':
          final id = _pendingCorrectionId;
          if (id == null) return const {'status': 'nothing_to_reject'};
          _pendingCorrectionId = null;
          final result = await service.reject(id);
          final offer = result['offerRemoval'] == true;
          return {
            'status': 'rejected',
            'offerRemoval': offer,
            'next': offer
                ? 'Offer to forget it instead (propose with remove true).'
                : 'Ask what the right value is.',
          };
      }
      return const {
        'status': 'ask',
        'question': 'Use propose, confirm or reject.'
      };
    } catch (error) {
      vlog('session', 'correction failed: $error');
      return const {
        'status': 'not_applied',
        'say': "That couldn't be changed just now."
      };
    }
  }

  Future<Map<String, dynamic>?> _retrieveMemory(
      Map<String, dynamic> args, bool Function() isCurrent) async {
    final notebookId = _activeNotebookId;
    final queryArg = args['query'];
    final questionArg = args['question'];
    final query = _redactor.redact(queryArg is String ? queryArg.trim() : '');
    final question =
        _redactor.redact(questionArg is String ? questionArg.trim() : '');
    final dedupKey = memoryQueryRoutingEnabled ? question : query;
    final generation = _memoryTurnGeneration;
    const empty = memoryQueryRoutingEnabled
        ? MemoryRetrieval.insufficient
        : MemoryRetrieval.empty;
    // Over-call guardrails: tiny query, identical repeat (within turn), per-turn cap.
    if (notebookId == null ||
        query.length < 2 ||
        dedupKey.length < 2 ||
        dedupKey == _lastMemoryQuery ||
        _memoryCallsThisTurn >= _maxMemoryCallsPerTurn) {
      return memoryToolResult(empty);
    }
    _memoryCallsThisTurn++;
    _lastMemoryQuery = dedupKey;
    final service = ref.read(retrieveMemoryServiceProvider);
    // User scope: every conversation the user has had, not just this one.
    Future<MemoryRetrieval> retrieve() => service.retrieveResult(
          query: query,
          question: memoryQueryRoutingEnabled ? question : null,
          notebookId: notebookId,
          scope: RetrievalScope.user,
        );
    // MEM0_RECALL_ENABLED: Mem0's memories and the computed facts, in parallel.
    final retrieval = mem0RecallEnabled
        ? await recallMemory(
            query: question.length >= 2 ? question : query,
            retrieve: retrieve,
            searchMem0: ref.read(mem0MemoryServiceProvider).search,
            dehydrate: (t) async =>
                (await ref.read(pseudonymServiceProvider).dehydrate(t)).text,
            rehydrate: ref.read(pseudonymServiceProvider).rehydrateModelOutput,
            // PR #61/#62's rules, as for the graph's recall: forgotten names
            // redacted, removed and blocked people left out.
            redact: _redactor.redact,
            blocked: _blockedIds,
            breaker: ref.read(mem0BreakerProvider),
          )
        : await retrieve();
    if (!isCurrent() || generation != _memoryTurnGeneration) return null;
    _recalledThisSession.addAll(retrieval.entityIds);
    if (retrieval.entityIds.isNotEmpty || retrieval.quotes.isNotEmpty) {
      _recall = RecallActivity(
        seq: ++_recallSeq,
        entityIds: retrieval.entityIds,
        quotes: retrieval.quotes,
        at: DateTime.now(),
      );
      _notifyUi();
    }
    return memoryToolResult(retrieval);
  }

  Future<void> _loadNotebookUnlocked(String notebookId) async {
    final clock = Stopwatch()..start();
    _timing.begin('notebook_open');
    // Who this account forgot, before anything is read or sent (LM-63).
    await _redactor.ensureLoaded();
    final commitService = ref.read(notebookCommitServiceProvider);
    // The snapshot and the saved conversation are independent reads, so they
    // share one round trip's wait. _loadHistory never throws.
    final history = _loadHistory(notebookId);
    // If the snapshot throws first, a later failure of this read must not
    // surface as an unhandled error.
    unawaited(history.then((_) {}, onError: (_) {}));
    final snapshot = await commitService.getNotebookSnapshot(notebookId);
    vlog('timing', 'open: snapshot +${clock.elapsedMilliseconds}ms');
    _activeNotebookId = notebookId;
    _greetingRows.clear();
    _recordedGreetings.clear();
    _history
      ..clear()
      ..addAll(await history);
    vlog('timing', 'open: saved turns +${clock.elapsedMilliseconds}ms');
    _savedTurnIds
      ..clear()
      ..addAll(_history.map((turn) => turn.turnId));
    _saveRetryAfter = null;
    _revision = snapshot?.revision ?? 0;
    state = snapshot == null ? JournalState.empty() : _adoptSnapshot(snapshot);
    await _restoreTurnsForNotebook(notebookId);
    _savedAtOpen = {for (final turn in _conversation) turn.turnId};
    _wentOffRecord = offTheRecord;
    vlog('timing', 'open: turn journal +${clock.elapsedMilliseconds}ms');
    _timing.end('notebook_open', fields: {
      'size': entityCountBucket(state.entities.length),
      'overlap': _timing.turnActive,
    });
  }

  /// The saved conversation, or none if it can't be read right now (the
  /// notebook still opens; a session then starts without that context).
  Future<List<ConversationTurn>> _loadHistory(String notebookId) async {
    try {
      final turns = await ref
          .read(transcriptStoreProvider)
          .load(notebookId)
          .timeout(const Duration(seconds: 5));
      vlog('session', 'loaded ${turns.length} saved turns');
      _warmSwap(_recentTexts(turns));
      return turns;
    } on KeysMissingException {
      // Not "unavailable": the phrase is needed (enterNotebook asks for it).
      rethrow;
    } on KeysLockedException {
      rethrow;
    } catch (error) {
      vlog('session', 'saved transcript unavailable: $error');
      return const [];
    }
  }

  /// Safely leaves the current notebook before loading another one.
  ///
  /// This is the one notebook-transition interface for route callers. It keeps
  /// the previous notebook authoritative until its transport is closed and its
  /// durable work has drained, so callbacks from the old socket can never be
  /// interpreted under the new notebook id.
  Future<NotebookTransitionResult> enterNotebook(
    String notebookId, {
    bool autoStart = false,
    bool offTheRecord = false,
    Future<bool> Function()? beforeOpening,
  }) {
    final intent = ++_lifecycleIntent;
    if (_activeNotebookId != notebookId) {
      // Invalidate synchronously. The serialized transition may wait behind a
      // connecting session, but its already-queued callbacks become inert now.
      _liveSessionGuard.invalidate();
    }
    return _serializeLifecycle(() async {
      if (intent != _lifecycleIntent) {
        return const NotebookTransitionResult.failure(
          'Notebook transition was superseded by a newer request.',
        );
      }
      if (_activeNotebookId != null && _activeNotebookId != notebookId) {
        final left = await _leaveNotebookUnlocked();
        if (!left.succeeded) return left;
        if (intent != _lifecycleIntent) {
          return const NotebookTransitionResult.failure(
            'Notebook transition was superseded by a newer request.',
          );
        }
      }

      final opening = _activeNotebookId != notebookId;
      if (opening) {
        try {
          await _loadNotebookUnlocked(notebookId);
        } on KeysMissingException {
          vlog('session', 'open notebook: this phone has no key');
          return const NotebookTransitionResult.needsKeys();
        } on KeysLockedException {
          return const NotebookTransitionResult.failure(
              KeysLockedException.message);
        } catch (error, stack) {
          vlog('session', 'open notebook failed: $error');
          debugPrintStack(stackTrace: stack);
          return const NotebookTransitionResult.failure(
            'Could not open that notebook. Check your connection and try again.',
          );
        }
        if (intent != _lifecycleIntent) {
          return const NotebookTransitionResult.failure(
            'Notebook transition was superseded by a newer request.',
          );
        }
      }

      // Chosen before starting (LM-50): applied before any session can.
      if (offTheRecord) setOffTheRecord(true);
      _startEarlierLoad(notebookId);

      // A new notebook opens with Lumen (greeting and all), unless
      // [beforeOpening] says no; one with an earlier conversation opens
      // quietly on its graph and transcript.
      final pickUp = ref.read(pickUpThreadProvider) == notebookId;
      if ((opening || autoStart) && (!_continuesConversation || pickUp)) {
        if (beforeOpening != null && !await beforeOpening()) {
          return const NotebookTransitionResult.success();
        }
        if (intent != _lifecycleIntent) {
          return const NotebookTransitionResult.failure(
            'Notebook transition was superseded by a newer request.',
          );
        }
        return _openWithLumenUnlocked();
      }
      return const NotebookTransitionResult.success();
    });
  }

  /// Starts the session as the page opens: the greeting plays while the
  /// socket connects, with nothing covering the page. After
  /// [openingTimeoutProvider] without going live, the attempt is dropped and
  /// the page offers Retry or opening without voice.
  Future<NotebookTransitionResult> _openWithLumenUnlocked() async {
    _setJoining(JoiningPhase.joining);
    _joiningTimer?.cancel();
    _joiningTimer = Timer(ref.read(openingTimeoutProvider), () {
      _joiningTimer = null;
      if (_joining != JoiningPhase.joining) return;
      vlog('session', 'Lumen did not join in time');
      _setJoining(JoiningPhase.failed);
      unawaited(endSession());
    });
    final result = await _startSessionUnlocked();
    _joiningTimer?.cancel();
    _joiningTimer = null;
    if (_joining == JoiningPhase.joining) {
      _setJoining(_status == SessionStatus.live || withoutMic
          ? JoiningPhase.none
          : identical(result, _lumenUnavailable)
              ? JoiningPhase.unavailable
              : JoiningPhase.failed);
    }
    return result;
  }

  void _setJoining(JoiningPhase phase) {
    if (_joining == phase) return;
    _joining = phase;
    _notifyUi();
  }

  /// Retry from the join-failed banner.
  Future<NotebookTransitionResult> retryJoining() {
    final intent = ++_lifecycleIntent;
    _setJoining(JoiningPhase.joining);
    if (_status == SessionStatus.idle || _status == SessionStatus.error) {
      _setStatus(SessionStatus.connecting);
    }
    return _serializeLifecycle(() {
      if (intent != _lifecycleIntent) {
        return Future.value(const NotebookTransitionResult.failure(
          'Session start was superseded by a newer request.',
        ));
      }
      if (_status == SessionStatus.error) _setStatus(SessionStatus.idle);
      return _openWithLumenUnlocked();
    });
  }

  /// "Open without voice" from the join-failed banner: the notebook stays
  /// open, and the mic starts a session whenever the user wants one.
  Future<void> openWithoutVoice() async {
    _joiningTimer?.cancel();
    _joiningTimer = null;
    _setJoining(JoiningPhase.none);
    if (_status != SessionStatus.idle) await endSession();
  }

  /// Backwards-compatible safe entry point for callers that only load.
  Future<NotebookTransitionResult> openNotebook(String notebookId) =>
      enterNotebook(notebookId);

  Future<NotebookTransitionResult> startSession() {
    final intent = ++_lifecycleIntent;
    _timing.begin('tap_to_mic_open');
    // Instant feedback: the dock shows "Lumen · Connecting" on the tap
    // itself, even while another lifecycle step finishes ahead of this
    // request in the serialized queue.
    if (_status == SessionStatus.idle || _status == SessionStatus.error) {
      _setStatus(SessionStatus.connecting);
    }
    return _serializeLifecycle(() {
      if (intent != _lifecycleIntent) {
        if (_status == SessionStatus.connecting && _live == null) {
          _setStatus(SessionStatus.idle);
        }
        return Future.value(
          const NotebookTransitionResult.failure(
            'Session start was superseded by a newer request.',
          ),
        );
      }
      return _startSessionUnlocked();
    });
  }

  // ─── Session lifecycle (plan: Flow 3) ─────────────────────────────────────
  //
  //   IDLE ─tap→ CONNECTING (the mic records from the tap) ─→ LIVE
  //   LIVE ─tap→ PAUSED (mic closed, stream end sent, socket kept) ─tap→ LIVE
  //   LIVE/PAUSED ─End→ ENDING → IDLE; the notebook stays open, resumable.
  //
  // A goAway or dropped socket reconnects by resumption handle without
  // changing state ([reconnecting] shows it). Nothing here creates a
  // notebook: sessions run only in the notebook the user opened.

  /// The mic pauses: capture stops and Gemini is told the stream ended, but
  /// the connection (and its context) stays for an instant resume.
  Future<void> pauseMic() => _serializeLifecycle(() async {
        if (_status != SessionStatus.live) return;
        _setStatus(SessionStatus.paused);
        _live?.sendAudioStreamEnd();
        try {
          await _capture?.stop();
        } catch (error) {
          vlog('session', 'mic pause failed: $error');
        }
        vlog('session', 'mic paused');
      });

  /// The mic resumes on the same connection, reconnecting by handle first
  /// if the connection lapsed while paused.
  Future<NotebookTransitionResult> resumeMic() => _serializeLifecycle(() async {
        if (_status != SessionStatus.paused) {
          return const NotebookTransitionResult.success();
        }
        final session = _session;
        if (session == null ||
            !_isCurrentLiveSession(session.binding, session.live)) {
          // Nothing to resume: start afresh (context is seeded again).
          await _closeLiveTransportUnlocked();
          return _startSessionUnlocked();
        }
        var capture = _capture;
        if (capture == null) {
          final mic = ref.read(micCaptureFactoryProvider)();
          // Still typing.
          if (!await mic.hasPermission()) {
            return const NotebookTransitionResult.success();
          }
          capture = _capture = mic;
          _echoGate = EchoGate(
              echoCancelled: await ref.read(echoCancellationProvider)())
            ..lumenAudible(_agentSpeaking, at: DateTime.now());
        }
        _setStatus(SessionStatus.live);
        try {
          await capture.start((pcm) => _onMicFrame(session.binding, pcm));
        } catch (error) {
          vlog('session', 'mic resume failed: $error');
          _setStatus(SessionStatus.paused);
          return const NotebookTransitionResult.failure(
            'The microphone could not restart. Try again.',
          );
        }
        vlog('session', 'mic resumed');
        if (_connectionLapsed) unawaited(_reconnect(session, 'resumed'));
        return const NotebookTransitionResult.success();
      });

  /// Sends a turn typed in the composer, live or with the mic paused. It is
  /// recorded at once as its own finalized user turn — saved, extracted and
  /// committed like a spoken one — and sent to Gemini so Lumen answers it.
  /// Typing while Lumen speaks interrupts it, as speaking over it does.
  /// While the connection is being restored the text waits, in order, and
  /// goes out once it is back. False when there is nothing to send or no
  /// live session to send it to.
  bool sendTypedTurn(String text) {
    final typed = text.trim();
    final session = _session;
    final live = _live;
    if (typed.isEmpty ||
        session == null ||
        live == null ||
        !_isCurrentLiveSession(session.binding, live) ||
        (_status != SessionStatus.live && _status != SessionStatus.paused)) {
      return false;
    }
    _memoryTurnGeneration++;
    _memoryUserTurnOpen = true;
    _memoryCallsThisTurn = 0;
    _lastMemoryQuery = null;
    final reply = _turnMachine.state.activeAssistant;
    if (reply != null && !reply.interrupted) {
      // The machine cuts the reply at the heard prefix and flushes playback;
      // the assembler and the speaker drop the reply's late chunks.
      _assembler.typedTurnInterrupted();
      _droppingCutOffReply = true;
      _liveAgentText = '';
      _agentTurnDone = false;
    } else if (_agentSpeaking) {
      // Gemini already completed the reply; only its audio is still queued.
      unawaited(_flushPlayback());
    }
    _setAwaitingReply(true);
    _dispatchTurn(TypedTurnSubmitted(
      text: typed,
      submittedAt: DateTime.now().toUtc().toIso8601String(),
    ));
    if (_reconnecting || _connectionLapsed) {
      _typedTurnsAwaitingConnection.add(typed);
      if (!_reconnecting) {
        unawaited(_reconnect(session, 'typed turn', whilePaused: true));
      }
      return true;
    }
    live.sendText(typed);
    return true;
  }

  /// Ends the voice session. The notebook stays open, and the next tap
  /// continues its conversation.
  Future<NotebookTransitionResult> endSession() {
    final intent = ++_lifecycleIntent;
    _liveSessionGuard.invalidate();
    _abortConnecting();
    return _serializeLifecycle(() async {
      if (intent != _lifecycleIntent) {
        return const NotebookTransitionResult.failure(
          'Session end was superseded by a newer request.',
        );
      }
      if (_status == SessionStatus.idle) {
        return const NotebookTransitionResult.success();
      }
      if (_joining == JoiningPhase.joining) _setJoining(JoiningPhase.none);
      _setStatus(SessionStatus.ending);
      await _closeLiveTransportUnlocked();
      _dispatchTurn(const SessionEnded());
      _setStatus(SessionStatus.idle);
      return const NotebookTransitionResult.success();
    });
  }

  /// A superseded start may still be waiting for its setup ack (up to 8 s),
  /// holding the lifecycle queue. Closing the half-open connection ends
  /// that wait at once, so what comes next (End, Retry) isn't kept waiting.
  void _abortConnecting() {
    final live = _live;
    if (live != null && _status == SessionStatus.connecting) {
      unawaited(live.close());
    }
  }

  /// A previous connection lapsed (goAway or drop) while paused; resuming
  /// reconnects first.
  bool _connectionLapsed = false;

  /// A reconnect by resumption handle is in progress.
  bool _reconnecting = false;

  /// A planned rebuild (EC-01) is not a lost connection: the dock does not
  /// show "Reconnecting" for it.
  bool get reconnecting => _reconnecting && !_rebuilding;

  /// EC-01 spike: rebuilds the session from saved context at a pause instead
  /// of letting Gemini compress its window. Null unless the flag is on and a
  /// session is live.
  ContextRebuildPolicy? _rebuildPolicy;
  Timer? _rebuildCheckTimer;
  bool _rebuilding = false;

  /// The next reply is the first after a rebuild; its latency is the one
  /// EC-10 compares with normal turns.
  bool _replyAfterRebuild = false;

  /// Waits this long after Lumen stops speaking before checking, so a user
  /// who answers at once is never cut into.
  static const _rebuildCheckDelay = Duration(milliseconds: 800);

  /// The session the user is in (null while idle or connecting).
  _PreparedLive? _session;

  /// Back on the record while another reconnect was running: go again.
  bool _reopenAfterReconnect = false;

  // Typed turns waiting for the connection to come back, in the order sent.
  final List<String> _typedTurnsAwaitingConnection = [];

  // A typed turn cut Lumen off: the reply's audio still in flight is dropped
  // until Gemini completes the cut-off turn (it sends `interrupted`, then
  // `turnComplete`, up to ~0.8 s later).
  bool _droppingCutOffReply = false;

  // Mic audio captured before the socket exists (the credential is still
  // being taken). Handed to the client, which buffers it until it may send.
  final List<Uint8List> _preconnectAudio = [];
  int _preconnectBytes = 0;

  // Mutes the mic while Lumen plays where nothing cancels its echo. Trusts
  // the mic until a session learns otherwise.
  EchoGate _echoGate = EchoGate(echoCancelled: true);

  void _onMicFrame(LiveSessionLease lease, Uint8List frame) {
    if (!_liveSessionGuard.isCurrent(lease)) return;
    if (_status == SessionStatus.paused || _status == SessionStatus.error) {
      return;
    }
    // Lumen's greeting has the floor on a new notebook's first session.
    if (!(_opening?.acceptsUserAudio ?? false)) return;
    final pcm = _echoGate.admit(frame, at: DateTime.now());
    final live = _live;
    if (live != null) {
      live.sendAudio(pcm);
      return;
    }
    _preconnectAudio.add(pcm);
    _preconnectBytes += pcm.length;
    while (_preconnectBytes > GeminiLiveClient.maxPendingAudioBytes) {
      _preconnectBytes -= _preconnectAudio.removeAt(0).length;
    }
  }

  // ─── Session start ────────────────────────────────────────────────────────

  Future<NotebookTransitionResult> _startSessionUnlocked() async {
    if (_status == SessionStatus.live || _status == SessionStatus.paused) {
      return const NotebookTransitionResult.success();
    }
    final notebookId = _activeNotebookId;
    if (notebookId == null) {
      _setStatus(SessionStatus.idle);
      return const NotebookTransitionResult.failure(
        'Open a notebook to start a session.',
      );
    }
    _setStatus(SessionStatus.connecting);
    // A new session holds nothing off the record.
    _turnMachine.holdAssistantOffRecord = false;
    // Whatever a failed session hasn't finished closing yet; replacing it
    // below would orphan it.
    if (_capture != null || _live != null || _session != null) {
      await _closeLiveTransportUnlocked();
    }
    // A notebook with earlier conversation continues it: no greeting, the
    // earlier turns go to Gemini as context, and the user has the floor
    // from the tap. A new notebook opens with Lumen's greeting.
    final continuing = _continuesConversation;
    final opening = _opening = SessionOpeningCoordinator();
    _openingChoice = null;
    _openingBrief = null;
    _openingClip = null;
    if (continuing) opening.markOpeningHeard();
    final lease = _liveSessionGuard.begin();

    try {
      vlog(
          'session',
          'notebook=$notebookId (${state.entities.length} entities, '
              '${continuing ? 'continuing' : 'new conversation'})');
      final mic = ref.read(micCaptureFactoryProvider)();
      // Without the microphone the conversation is typed: see [withoutMic].
      final capture = await mic.hasPermission() ? mic : null;
      if (!_liveSessionGuard.isCurrent(lease)) return _superseded;
      // Record from the tap (the pre-connect buffer): nothing said while
      // Lumen connects is lost.
      _preconnectAudio.clear();
      _preconnectBytes = 0;
      _capture = capture;
      await capture?.start((pcm) => _onMicFrame(lease, pcm));
      if (_timing.isOpen('tap_to_mic_open')) _timing.end('tap_to_mic_open');
      if (!_liveSessionGuard.isCurrent(lease)) return _superseded;
      final echoCancelled = await ref.read(echoCancellationProvider)();
      _echoGate = EchoGate(echoCancelled: echoCancelled)
        ..lumenAudible(_agentSpeaking, at: DateTime.now());
      vlog(
          'session',
          capture == null
              ? 'no microphone: typing only'
              : 'mic capture started'
                  '${echoCancelled ? '' : ' (no echo cancellation: mic muted while Lumen plays)'}');

      final prepared =
          await _prepareLiveUnlocked(lease, continuing: continuing);
      if (prepared == null) return _superseded;
      return await _activateUnlocked(prepared, continuing: continuing);
    } catch (error, stack) {
      // Superseded (End, Retry, another notebook): whoever superseded it
      // cleans up; this attempt is not an error.
      if (!_liveSessionGuard.isCurrent(lease)) return _superseded;
      debugPrint('[journal] startSession failed: $error\n$stack');
      await _closeLiveTransportUnlocked();
      _setStatus(SessionStatus.error);
      if (error is LumenUnavailable) return _lumenUnavailable;
      return const NotebookTransitionResult.failure(
        'Could not start the session. Check your connection and try again.',
      );
    }
  }

  static const _lumenUnavailable = NotebookTransitionResult.failure(
    "Lumen is having trouble right now. It isn't your connection. Please try "
    'again in a little while.',
  );

  static const _superseded = NotebookTransitionResult.failure(
    'Session start was superseded by another notebook transition.',
  );

  /// Everything a session needs besides the mic. Independent steps run in
  /// parallel; the socket needs the credential first. Returns null when a
  /// newer lifecycle request superseded this one.
  Future<_PreparedLive?> _prepareLiveUnlocked(
    LiveSessionLease lease, {
    required bool continuing,
  }) async {
    final clock = Stopwatch()..start();
    void mark(String stage) =>
        vlog('timing', '$stage +${clock.elapsedMilliseconds}ms');

    final notebookId = _activeNotebookId;
    if (notebookId == null) {
      throw StateError('No active notebook is available');
    }

    // Agent-audio playback is optional (the session still captures voice and
    // builds the graph without it). The app-level player was started at
    // sign-in; waiting for it is timeout-capped and runs in parallel, never
    // in front of the socket. The audio session is configured natively by
    // the voice engine, which the mic and the player share.
    final playbackReady = _attachPlayer(ref.read(audioOutputProvider));
    final greetingReady =
        continuing ? Future<StandardOpening?>.value() : _loadOpening();
    if (!continuing) {
      // Greet as soon as the speaker is ready, while the socket is still
      // connecting — the greeting covers the connection time. The mic stays
      // gated until the greeting is heard.
      unawaited(Future.wait([playbackReady, greetingReady]).then((_) {
        if (_liveSessionGuard.isCurrent(lease)) _startGreeting();
      }));
    }
    final liveSession = await _takeCredential(notebookId, mark);
    if (!_liveSessionGuard.isCurrent(lease)) return null;
    if (liveSession is LiveSessionRejected) {
      throw LumenUnavailable('live session rejected: ${liveSession.code}');
    }
    final readySession = liveSession as LiveSessionReady;
    // The temporary Gemini credential authenticates the socket; it is not a
    // stable application identity. Mint a separate id for turn ownership and
    // stale-result checks within this live conversation.
    final conversationSessionId =
        commit_service.NotebookCommitService.newRequestId();
    final binding = lease.bind(
      notebookId: notebookId,
      sessionId: conversationSessionId,
    );

    final live = ref.read(liveClientFactoryProvider)(
      sessionToken: readySession.sessionToken,
      model: readySession.model,
    );
    final prepared = _PreparedLive(
      binding: binding,
      notebookId: notebookId,
      conversationSessionId: conversationSessionId,
      live: live,
      gate: LiveSignalGate(),
      tokenExpiresAt: readySession.expiresAt,
    );
    bool isCurrent() => _isCurrentLiveSession(binding, live);
    void signal(LiveSignal value) {
      if (isCurrent()) prepared.gate.receive(value);
    }

    live
      ..onTranscript = (chunk, isFinal) {
        signal(UserTranscript(chunk, isFinal));
      }
      ..onAgentTranscript = (chunk, isFinal) {
        signal(AgentTranscript(chunk, isFinal));
      }
      ..onAudio = (pcm, sampleRate) {
        signal(AgentAudio(pcm, sampleRate));
      }
      ..onInterrupted = () {
        signal(const InterruptedSignal());
      }
      ..onTurnComplete = () {
        signal(const TurnCompleteSignal());
      }
      ..onToolCall = (name, args) async {
        if (!isCurrent()) return null;
        Map<String, dynamic>? result;
        if (name == 'get_relevant_memory') {
          result = await _retrieveMemory(args, isCurrent);
        } else if (name == 'correct_memory') {
          result = await _correctMemory(args);
        } else if (name == 'get_questions') {
          result = _nextQuestions();
        } else {
          result = const {};
        }
        if (!isCurrent()) return null;
        final note = _sessionState.toToolNote();
        if (result == null || result.isEmpty || note.isEmpty) return result;
        return {...result, 'conversationSoFar': note};
      }
      ..onUsage = (promptTokens) {
        if (isCurrent()) _rebuildPolicy?.observedWindow(promptTokens);
      }
      ..onGoAway = (timeLeft) {
        if (!isCurrent() || !identical(_session, prepared)) return;
        vlog('session', 'Gemini will close this connection in $timeLeft');
        unawaited(_reconnect(prepared, 'goAway'));
      }
      ..onError = (error) {
        // Errors while connecting surface through the awaited setup; a
        // reconnect handles its own attempts.
        if (!isCurrent() || !identical(_session, prepared)) return;
        if (_reconnecting) return;
        vlog('session', 'connection lost: $error');
        unawaited(_reconnect(prepared, 'connection lost'));
      };
    _live = live;

    // Continuing: earlier turns go first, then what the user already said.
    if (continuing) live.holdInput();
    for (final pcm in _preconnectAudio) {
      live.sendAudio(pcm);
    }
    _preconnectAudio.clear();
    _preconnectBytes = 0;

    await live.connect();
    await live.whenSetupComplete.timeout(const Duration(seconds: 8));
    if (!isCurrent()) return null;
    mark('setup complete');
    final playbackOk = await playbackReady;
    await greetingReady;
    if (!isCurrent()) return null;
    mark(playbackOk ? 'playback ready' : 'playback unavailable');
    return prepared;
  }

  /// The prepared session becomes the user's live session: the turn machine
  /// learns its identity, signals start flowing, and — when continuing —
  /// the earlier conversation is sent ahead of the buffered mic audio.
  Future<NotebookTransitionResult> _activateUnlocked(
    _PreparedLive prepared, {
    required bool continuing,
  }) async {
    bool isCurrent() => _isCurrentLiveSession(prepared.binding, prepared.live);
    _session = prepared;
    _connectionLapsed = false;
    // Typed turns an earlier connection never sent reach Gemini as context
    // (sendHistory below), not as new turns to answer.
    _typedTurnsAwaitingConnection.clear();
    _droppingCutOffReply = false;
    _sessionStartedAt = DateTime.now();
    _recalledThisSession.clear();
    _lumenSaidThisSession.clear();
    _sessionState = SessionState.empty;
    _sessionStateTurnIds.clear();
    _sessionStateStored = false;
    // Not awaited: the session starts at once; a saved state that arrives
    // after the first turns is adopted only if this one is still empty.
    unawaited(_restoreSessionState(prepared.notebookId));
    final rebuildConfig = ref.read(contextRebuildConfigProvider);
    _rebuildPolicy = rebuildConfig == null
        ? null
        : ContextRebuildPolicy(rebuildConfig, startedAt: _sessionStartedAt!);
    // A live Gemini socket and an active turn-processing session are two
    // separate states. Establish the turn-machine identity before anything
    // arrives so transcripts can be finalized, extracted, and committed
    // against the loaded notebook revision.
    _dispatchTurn(SessionStarted(
      sessionId: prepared.conversationSessionId,
      notebookId: prepared.notebookId,
      revision: _revision,
    ));
    // A notebook continued after leaving drafts its card again.
    if (!offTheRecord) {
      ref.read(cardDrafterProvider).start(prepared.notebookId);
    }
    _setStatus(_capture == null ? SessionStatus.paused : SessionStatus.live);
    if (!continuing) _startGreeting();
    prepared.gate.activate((signal) {
      if (isCurrent()) _handleSignal(signal);
    });
    // Gemini plans from the graph summary given up front, ahead of anything
    // the user says, instead of stopping to fetch it with a tool call before
    // each reply (~0.5 s a turn). Continuing, the earlier turns follow it.
    prepared.live.sendHistory(
      continuing
          ? resumeContext(
              conversation: _lumenConversation,
              entries: state.entries,
            )
          : const [],
      note: continuing ? resumeNote : null,
      // A new notebook: the greeting's exact words and its brief lead, so
      // Gemini never greets again or repeats the question.
      context: openingContext(
        openingLine: continuing ? null : _openingClip?.text,
        brief: continuing ? null : _openingBrief,
        briefAlreadyRaised: _openingChoice != OpeningChoice.brief,
        graphSummary: _buildGraphSummary(),
        sinceLastTalk: _sinceLastTalk(continuing: continuing),
      ),
    );
    if (continuing) prepared.live.releaseInput();
    if (ref.read(pickUpThreadProvider) == prepared.notebookId) {
      ref.read(pickUpThreadProvider.notifier).state = null;
      prepared.live.sendText(pickUpThreadNote);
    }
    vlog('timing', 'live');
    if (_reopenOnActivation) {
      _reopenOnActivation = false;
      _turnMachine.holdAssistantOffRecord = true;
      unawaited(_reopenWithSavedContext(prepared, reason: 'forgot someone'));
    }
    return const NotebookTransitionResult.success();
  }

  /// Reconnects [session] by its resumption handle: the same token while it
  /// can still start a connection (within its 30 min life), otherwise a
  /// fresh one. Context stays on Gemini's side, so nothing is re-sent. While
  /// paused, it only marks the connection lapsed; resuming reconnects.
  /// A typed turn reconnects even while paused ([whilePaused]): the
  /// composer keeps the mic off but still needs the connection.
  Future<void> _reconnect(
    _PreparedLive session,
    String reason, {
    bool whilePaused = false,
    bool fresh = false,
  }) async {
    bool isCurrent() =>
        _isCurrentLiveSession(session.binding, session.live) &&
        identical(_session, session);
    if (_reconnecting || !isCurrent()) return;
    if (_status == SessionStatus.error) return;
    final live = session.live;
    if (_status == SessionStatus.paused && !whilePaused) {
      vlog('session', 'connection lapsed while paused ($reason)');
      _connectionLapsed = true;
      await live.close();
      return;
    }
    if (live.resumptionHandle == null && !fresh) {
      debugPrint('[journal] Gemini Live error without a resumption handle: '
          '$reason');
      _failLiveSession(isCurrent);
      return;
    }
    _reconnecting = true;
    _notifyUi();
    vlog('session', 'reconnecting by handle ($reason)');
    try {
      for (var attempt = 0; attempt < 3; attempt++) {
        if (!isCurrent()) return;
        if (attempt > 0) {
          await Future<void>.delayed(Duration(milliseconds: 500 << attempt));
          if (!isCurrent()) return;
        }
        try {
          String? token;
          final tokenUsable = DateTime.now()
              .add(const Duration(minutes: 1))
              .isBefore(session.tokenExpiresAt);
          // A new conversation gets a new token, not the one the old used.
          if (fresh || attempt > 0 || !tokenUsable) {
            final outcome =
                await _takeCredential(session.notebookId, (stage) {});
            if (outcome is! LiveSessionReady) {
              throw StateError('no token for reconnect');
            }
            token = outcome.sessionToken;
            session.tokenExpiresAt = outcome.expiresAt;
          }
          if (!isCurrent()) return;
          await live.reconnect(sessionToken: token);
          await live.whenSetupComplete.timeout(const Duration(seconds: 8));
          _connectionLapsed = false;
          vlog('session', 'reconnected (attempt ${attempt + 1})');
          if (fresh) {
            // Saved turns only: the off-record ones are not in this list.
            final continuing = _continuesConversation;
            if (continuing) {
              // EC-05: the same conversation goes on, from stored state.
              final built = _materialisedContext();
              live.sendHistory(built.turns,
                  note: resumeNote, context: built.context);
            } else {
              live.sendHistory(
                const [],
                context: openingContext(
                  openingLine: null,
                  brief: null,
                  briefAlreadyRaised: true,
                  graphSummary: _buildGraphSummary(),
                ),
              );
            }
            live.releaseInput();
            _turnMachine.holdAssistantOffRecord = false;
          }
          // A cut-off reply's turn ended with the old connection.
          _droppingCutOffReply = false;
          for (final typed in _typedTurnsAwaitingConnection) {
            live.sendText(typed);
          }
          _typedTurnsAwaitingConnection.clear();
          return;
        } catch (error) {
          vlog('session', 'reconnect attempt ${attempt + 1} failed: $error');
        }
      }
      if (isCurrent()) {
        debugPrint('[journal] Gemini Live could not reconnect');
        _failLiveSession(isCurrent);
      }
    } finally {
      _reconnecting = false;
      _notifyUi();
      if (_reopenAfterReconnect) {
        _reopenAfterReconnect = false;
        unawaited(_reopenWithSavedContext(session));
      }
    }
  }

  /// The connection is gone for good. The dock shows idle in error, so the
  /// mic stops now and the transport closes next: a socket left open would
  /// keep taking audio and saving turns with no sign of it, and its close
  /// would start a reconnect with no tap.
  void _failLiveSession(bool Function() isCurrent) {
    _setStatus(SessionStatus.error);
    final capture = _capture;
    _capture = null;
    if (capture != null) {
      unawaited(capture.stop().catchError((Object error) {
        vlog('session', 'mic shutdown failed: ${error.runtimeType}');
      }));
    }
    unawaited(_serializeLifecycle(() async {
      if (isCurrent()) await _closeLiveTransportUnlocked();
    }));
  }

  /// Plays the chosen opening clip through this session's player, once.
  /// Without a clip or a speaker there is nothing to wait for, so the floor
  /// passes to the user immediately.
  void _startGreeting() {
    final opening = _opening;
    if (opening == null || !opening.claimGreeting()) return;
    final clip = _openingClip;
    final player = _player;
    if (clip == null) {
      if (opening.markOpeningHeard()) vlog('session', 'no greeting clip');
      return;
    }
    final now = DateTime.now().toUtc().toIso8601String();
    final greeting = ConversationTurn(
      turnId: 'lumen-greeting-$now',
      role: Speaker.assistant,
      text: clip.text,
      createdAt: now,
      startedAt: now,
    );
    _greetingRows.add(greeting);
    if (!offTheRecord) {
      // Saved like any Lumen turn, so the closing card and the next brief
      // see what the greeting asked, and whether the user took it up.
      _recordedGreetings.add(greeting);
      _saveNewTurns(_activeNotebookId);
      _sessionState = _sessionState.observe(
        speaker: Speaker.assistant,
        text: _redactor.redact(clip.text),
        known: state.entities.values.map((entity) => entity.name),
      );
    }
    var fed = false;
    if (player != null) {
      // The words ride on the pill while the voice plays and leave when it
      // drains (the completed-turn path in _setAgentSpeaking).
      _liveAgentText = clip.text;
      _agentTurnDone = true;
      for (final chunk in clip.chunks(const Duration(milliseconds: 250))) {
        fed = player.feed(
              chunk,
              sampleRate: clip.sampleRate,
              audible: _audible,
            ) ||
            fed;
      }
    }
    if (fed) {
      vlog('timing', 'greeting playing (${clip.duration.inMilliseconds}ms)');
      _openingPlayed();
    } else {
      _liveAgentText = '';
      _agentTurnDone = false;
      if (opening.markOpeningHeard()) {
        vlog('session', 'greeting unplayable — user turn enabled');
      }
    }
    _notifyUi();
  }

  /// Chooses this session's opening — synchronously, over whatever the
  /// sign-in load already has (never waiting on it) — and loads its clip.
  /// Only a bundled clip's asset load is awaited; a brief carries its audio.
  Future<StandardOpening?> _loadOpening() {
    final prep = ref.read(openingPrepProvider);
    final state = prep.current;
    final now = DateTime.now();
    final choice = _openingChoice = chooseOpening(
      state: state,
      knownNewAccount: prep.knownNewAccount,
      now: now,
    );
    // A brief 21+ days old is stale: neither played nor sent to Gemini.
    final current = state?.brief;
    _lastBriefAt = current?.createdAt;
    final brief = _openingBrief =
        current == null || current.staleAt(now) ? null : current;
    vlog('session', 'opening: ${choice.name}');
    final opening = _opening;
    final clip = switch (choice) {
      OpeningChoice.brief => Future<StandardOpening?>.value(StandardOpening(
          text: brief!.openingLine,
          pcm: brief.pcm,
          sampleRate: brief.sampleRate,
        )),
      OpeningChoice.intro => _loadBundled(choice, StandardOpening.load),
      OpeningChoice.fallback =>
        _loadBundled(choice, StandardOpening.loadReturning),
    };
    return clip.then((loaded) {
      // A load that lands after a newer session started is not its clip.
      if (identical(_opening, opening)) _openingClip = loaded;
      return loaded;
    });
  }

  Future<StandardOpening?> _loadBundled(
    OpeningChoice choice,
    Future<StandardOpening> Function(AssetBundle) load,
  ) {
    return _bundledOpenings[choice] ??= load(rootBundle).then(
      (clip) => clip,
      onError: (Object error) {
        debugPrint('[journal] ${choice.name} clip unavailable: $error');
        _bundledOpenings.remove(choice);
        return null;
      },
    );
  }

  /// The chosen clip actually played. The intro plays only in the first
  /// session of a sign-up run; a brief plays once, on every device.
  void _openingPlayed() {
    final prep = ref.read(openingPrepProvider);
    switch (_openingChoice) {
      case OpeningChoice.intro:
        prep.markIntroPlayed();
      case OpeningChoice.brief:
        final brief = _openingBrief!;
        // A refresh may have landed a newer brief since the choice; only
        // the one that played is marked here.
        final current = prep.current?.brief;
        if (current != null &&
            current.createdAt.isAtSameMomentAs(brief.createdAt)) {
          prep.markPlayedLocally();
        }
        unawaited(Future<void>.sync(
          () =>
              ref.read(sessionBriefServiceProvider).markPlayed(brief.createdAt),
        ).then(
          (_) => vlog('session', 'session brief marked played'),
          onError: (Object error) => vlog(
              'session', 'marking the session brief played failed: $error'),
        ));
      case OpeningChoice.fallback:
      case null:
        break;
    }
  }

  /// One Gemini signal, now that the session is the user's.
  void _handleSignal(LiveSignal signal) {
    // Failed, and the close is on its way: nothing more counts.
    if (_status == SessionStatus.error) return;
    switch (signal) {
      // Meaningful transcript events, not cumulative sentence callbacks:
      // interim text is replaceable, and only a finalized, immutable
      // transcript may reach the graph.
      case UserTranscript(:final text, :final isFinal):
        if (text.trim().isNotEmpty && !_memoryUserTurnOpen) {
          _memoryTurnGeneration++;
          _memoryUserTurnOpen = true;
          _memoryCallsThisTurn = 0;
          _lastMemoryQuery = null;
        }
        if (text.isEmpty && !isFinal) return;
        if (text.trim().isNotEmpty) _userStillSpeaking();
        // The wait starts at the user's last transcribed words while no
        // reply plays (ReplyTimer's rule): transcription has no ordering
        // guarantee against the reply, so `isFinal` can land mid-reply or
        // only with turnComplete.
        if (text.trim().isNotEmpty && !_timingReplying) {
          _userSpokeAt = _timing.now;
        }
        final events =
            isFinal ? _assembler.userFinal(text) : _assembler.userChunk(text);
        for (final event in events) {
          if (event is InterimTranscript) _setTranscript(event.text);
          _dispatchTurn(event);
        }
      case AgentTranscript(:final text, :final isFinal):
        // A reply cut off by a typed turn still trails words; they don't
        // answer the new turn.
        if (text.trim().isNotEmpty && !_droppingCutOffReply) {
          _setAwaitingReply(false);
        }
        final events = isFinal
            ? _assembler.assistantFinal(text)
            : _assembler.assistantChunk(text);
        for (final event in events) {
          _dispatchTurn(event);
        }
      case AgentAudio(:final pcm, :final sampleRate):
        if (_droppingCutOffReply) return;
        if (!_timingReplying) {
          _timingReplying = true;
          final spokeAt = _userSpokeAt;
          _userSpokeAt = null;
          if (spokeAt != null) {
            _timing.span('user_turn_end_to_first_audio', since: spokeAt);
          }
        }
        // Muted audio still runs the playback clock, so the dock keeps
        // showing that Lumen has the floor.
        final fed = _player?.feed(
              pcm,
              sampleRate: sampleRate,
              audible: _audible,
            ) ??
            false;
        if (!fed) _markAgentSpeaking();
      case InterruptedSignal():
        _memoryTurnGeneration++;
        _memoryUserTurnOpen = false;
        _timingReplying = false;
        // Gemini supplies audio and transcription without a trustworthy
        // word-level alignment. Queuing PCM therefore cannot prove any text
        // was physically heard. The null boundary safely skips durable
        // extraction for this interrupted assistant turn, while the emitted
        // FlushPlayback effect discards the queued audio.
        for (final event in _assembler.interrupted(null)) {
          _dispatchTurn(event);
        }
      case TurnCompleteSignal():
        _memoryTurnGeneration++;
        _memoryUserTurnOpen = false;
        // Spoken to and answered without audio: the wait never ended.
        if (_userSpokeAt != null && !_timingReplying) {
          _timing.end('user_turn_end_to_first_audio');
        }
        _userSpokeAt = null;
        _timingReplying = false;
        // Lumen may end a turn without speaking; that ends the wait too,
        // unless it is the cut-off reply's own completion.
        if (!_droppingCutOffReply) {
          _setAwaitingReply(false);
          _rebuildPolicy?.turnCompleted(tokens: _unbudgetedTokens);
          _unbudgetedTokens = 0;
        }
        _droppingCutOffReply = false;
        _memoryCallsThisTurn = 0;
        _lastMemoryQuery = null;
        for (final event in _assembler.turnComplete()) {
          _dispatchTurn(event);
        }
        // With a playback clock, Lumen stops "speaking" when its queued
        // audio drains — usually seconds after Gemini's turn completes.
        if (_player == null) _clearAgentSpeaking();
        // A turn with no audio still playing never flips speaking off, so
        // it schedules the rebuild check itself (EC-01).
        if (!_agentSpeaking) _scheduleRebuildCheck();
    }
  }

  /// The user's held token (fetched at sign-in), or — when none can be had,
  /// e.g. the user-scoped route isn't deployed yet — one from the notebook's
  /// own route.
  Future<LiveSessionOutcome> _takeCredential(
    String notebookId,
    void Function(String stage) mark,
  ) async {
    final held = await ref.read(liveCredentialsProvider).take();
    if (held != null) {
      mark('credential (held)');
      return held;
    }
    final outcome = await ref
        .read(notebookRuntimeServiceProvider)
        .startLiveSession(notebookId);
    mark('credential (notebook route)');
    return outcome;
  }

  /// Attaches the app-level player and wires its playback clock to the dock.
  /// False when playback is unavailable (the session continues without it).
  Future<bool> _attachPlayer(AudioOutput output) async {
    final player = await output.whenReady();
    if (player == null || player.isDisposed) {
      debugPrint('[journal] agent-audio playback unavailable, continuing '
          'without it');
      return false;
    }
    if (identical(_player, player)) return true;
    _detachPlayer();
    void listener() {
      if (identical(_player, player)) {
        _setAgentSpeaking(player.speaking.value);
      }
    }

    player.speaking.addListener(listener);
    _player = player;
    _speakingListener = listener;
    vlog('playback', 'agent-audio playback attached');
    return true;
  }

  void _detachPlayer() {
    final player = _player;
    final listener = _speakingListener;
    _player = null;
    _speakingListener = null;
    if (player != null && listener != null && !player.isDisposed) {
      player.speaking.removeListener(listener);
    }
  }

  /// Silences what this session queued; the player itself belongs to the
  /// app and stays up for the next session. Never waits long: a stalled
  /// backend must not hold up a session ending.
  Future<void> _releasePlayer(PcmPlayer player) async {
    try {
      await player.flush().timeout(const Duration(seconds: 2));
    } catch (error) {
      vlog('playback', 'player flush incomplete: $error');
    }
  }

  static const liveTools = [
    {
      'function_declarations': [
        {
          'name': 'get_relevant_memory',
          'description':
              'Retrieve what the user said before about a topic: related entities and how they connect, and their own words from earlier conversations. Call it only when the user refers back to something from before or asks what they told you, not to find something to talk about. Distinct from the graph summary given at the start. For planning only — never read aloud.',
          'parameters': {
            'type': 'object',
            'properties': {
              'query': {
                'type': 'string',
                'description':
                    'A few words to recall: a name, a topic, or a phrase.',
              },
              if (memoryQueryRoutingEnabled)
                'question': {
                  'type': 'string',
                  'description':
                      'The full current user question, preserving time and calculation wording.',
                },
            },
            'required': ['query', if (memoryQueryRoutingEnabled) 'question'],
          },
        },
        {
          'name': 'get_questions',
          'description':
              'Get the open questions worth asking next: about what the user just mentioned, about other things in this conversation, and pairs of things that may be connected. Call it whenever you are about to ask a question, and only then. For planning only — never read aloud.',
        },
        {
          'name': 'correct_memory',
          'description':
              'Change or forget something stored about the user, only when they say something YOU said about them is wrong, or ask you to forget a detail. A new or changed value the user simply tells you ("my goal is 8k now") is not a correction: do not call this; it is recorded on its own. First call with action "propose": say the returned read-back sentence exactly and wait. Call "confirm" only after a clear yes, "reject" after a no. Never read this aloud.',
          'parameters': {
            'type': 'object',
            'properties': {
              'action': {
                'type': 'string',
                'enum': ['propose', 'confirm', 'reject'],
              },
              'about': {
                'type': 'string',
                'description':
                    'The thing the fact is about, as the user names it ("savings goal").',
              },
              'attribute': {
                'type': 'string',
                'description':
                    'Which detail, when the thing has several ("amount", "due day").',
              },
              'value': {
                'type': 'string',
                'description': 'The right value, as said ("7k", "the 2nd").',
              },
              'unit': {'type': 'string'},
              'date': {
                'type': 'string',
                'description':
                    'The right date, YYYY-MM-DD, when the date was wrong.',
              },
              'status': {
                'type': 'string',
                'enum': ['done', 'planned', 'called off'],
              },
              'belongs_to': {
                'type': 'string',
                'description':
                    'Who or what it really belongs to, when it was attributed wrongly.',
              },
              'remove': {
                'type': 'boolean',
                'description':
                    'True to forget the fact instead of changing it.',
              },
            },
            'required': ['action'],
          },
        },
      ],
    },
  ];

  /// Waits until the tracked effect tail stops growing and the turn machine
  /// has no durable work left. Completing one effect may dispatch the next,
  /// so a single await of the current tail is not sufficient.
  Future<TurnEffectDrainOutcome> drain({
    Duration timeout = const Duration(seconds: 15),
  }) {
    return _effectQueue.drain(
      hasPendingWork: () => _turnMachine.state.pending.isNotEmpty,
      timeout: timeout,
    );
  }

  Future<void> _closeLiveTransportUnlocked() async {
    // Invalidate before the first await. A socket or microphone callback may
    // already be queued even though resource shutdown has started.
    _liveSessionGuard.invalidate();
    _setAwaitingReply(false);
    for (final timer in _finalizationTimers.values) {
      timer.cancel();
    }
    _finalizationTimers.clear();
    _clearAgentSpeaking();
    _clearLiveText();
    _opening = null;
    _session?.gate.dispose();
    _session = null;
    _rebuildCheckTimer?.cancel();
    _rebuildCheckTimer = null;
    _rebuildPolicy = null;
    _replyAfterRebuild = false;
    _connectionLapsed = false;
    _typedTurnsAwaitingConnection.clear();
    _droppingCutOffReply = false;
    _preconnectAudio.clear();
    _preconnectBytes = 0;

    final capture = _capture;
    final live = _live;
    final player = _player;
    _capture = null;
    _live = null;
    _detachPlayer();

    try {
      await capture?.stop();
    } catch (error, stack) {
      vlog('session', 'mic shutdown failed: $error');
      debugPrintStack(stackTrace: stack);
    }
    try {
      await live?.close();
    } catch (error, stack) {
      vlog('session', 'live transport shutdown failed: $error');
      debugPrintStack(stackTrace: stack);
    }
    if (player != null) await _releasePlayer(player);
    _assembler.reset();
  }

  /// Leaving for the closing card: returns as soon as the live transport is
  /// closed, so the card can show at once. Draining the last writes, marking
  /// the notebook ended and asking for its final card finish in the
  /// background, tracked in [leavingNotebooksProvider]; a failure there is a
  /// [LeaveIncomplete] the card screen shows and can retry. A visit that has
  /// saved nothing off the record returns when the leave is over instead, so
  /// the result can say there is no card (`nothingSaved`).
  Future<NotebookTransitionResult> leaveNotebookForCard() {
    final transportClosed = Completer<NotebookTransitionResult>();
    final finished = Completer<void>();
    String? closedId;
    leaveNotebook(onTransportClosed: (notebookId) {
      closedId = notebookId;
      ref.read(leavingNotebooksProvider).track(notebookId, finished.future);
      transportClosed.complete(const NotebookTransitionResult.success());
    }).then((result) {
      if (!transportClosed.isCompleted) {
        // Ended (or was superseded) before the transport closed: nothing
        // runs in the background, so the caller gets the result itself.
        transportClosed.complete(result);
        return;
      }
      if (result.succeeded) {
        finished.complete();
      } else {
        finished.completeError(LeaveIncomplete(
          message: result.message,
          retry: () async {
            // Only if the notebook is still the one this leave left.
            if (_activeNotebookId == closedId) await leaveNotebookForCard();
          },
        ));
      }
    });
    return transportClosed.future;
  }

  /// Stops realtime input, drains notebook-scoped writes, and then releases
  /// the active notebook identity. Callers may navigate only after success.
  /// [onTransportClosed] runs once the live input is closed, before the
  /// drain; not at all while the visit has nothing saved (off the record, or
  /// nobody spoke), as only the finished leave can tell whether it kept anything.
  Future<NotebookTransitionResult> leaveNotebook({
    void Function(String notebookId)? onTransportClosed,
  }) {
    // The operation itself is serialized, but stale realtime callbacks must be
    // rejected immediately while it waits for an in-progress start operation.
    final intent = ++_lifecycleIntent;
    _liveSessionGuard.invalidate();
    _abortConnecting();
    return _serializeLifecycle(() {
      if (intent != _lifecycleIntent) {
        return Future.value(
          const NotebookTransitionResult.failure(
            'Notebook transition was superseded by a newer request.',
          ),
        );
      }
      return _leaveNotebookUnlocked(onTransportClosed: onTransportClosed);
    });
  }

  Future<NotebookTransitionResult> _leaveNotebookUnlocked({
    void Function(String notebookId)? onTransportClosed,
  }) async {
    final notebookId = _activeNotebookId;
    final shouldEndNotebook = _sessionStartedAt != null;
    if (notebookId == null && _status == SessionStatus.idle) {
      return const NotebookTransitionResult.success();
    }
    // LM-50: the switch was on and no turn of this visit was saved. Judged
    // after the drain below, which settles turns finalized before the switch.
    bool offRecordOnly() =>
        _wentOffRecord &&
        _conversation.every((turn) => _savedAtOpen.contains(turn.turnId));
    // Or nobody has said anything here, now or before.
    bool nothingKept() => offRecordOnly() || !hasSavedTurns;

    _setStatus(SessionStatus.ending);
    // The final card is written after the drain; no draft may race it.
    if (notebookId != null) ref.read(cardDrafterProvider).stop(notebookId);
    await _closeLiveTransportUnlocked();
    _dispatchTurn(const SessionEnded());
    // Turns are only added from here on, so a visit that has saved something
    // by now is not "nothing saved" after the drain either.
    if (notebookId != null && !nothingKept()) {
      onTransportClosed?.call(notebookId);
    }

    // Set only once the notebook is really over (ended_at saved).
    String? closedNotebookId;
    var nothingSaved = false;
    if (notebookId != null) {
      final outcome = await drain();
      if (!outcome.isCompleted) {
        // The live input is closed, but the notebook identity and durable
        // checkpoints stay intact. A later retry can finish the same work;
        // marking the notebook ended here would strand pending turns.
        vlog(
          'session',
          'notebook end deferred: ${outcome.status.name}'
              '${outcome.error == null ? '' : ' (${outcome.error})'}',
        );
        _muted = false;
        _setStatus(SessionStatus.error);
        return const NotebookTransitionResult.failure(
          'Your latest journal changes are still saving. Try leaving again.',
        );
      }
      if (nothingKept()) {
        // Nothing of this visit is kept: no end mark, no card, no brief. A
        // notebook that looks empty is offered to the server, which alone
        // decides (this check can be wrong if history failed to load).
        if (!hasSavedTurns) {
          try {
            // Nothing shows while this waits, so it is not waited on for long.
            await ref
                .read(supabaseServiceProvider)
                .deleteEmptyNotebook(notebookId)
                .timeout(const Duration(seconds: 5));
          } catch (error) {
            // An empty "Untitled" row is the worst case; leaving still works.
            vlog('session', 'empty notebook not removed: ${error.runtimeType}');
          }
        }
        nothingSaved = true;
      } else if (shouldEndNotebook) {
        try {
          final service = ref.read(supabaseServiceProvider);
          await service.endNotebook(notebookId);
        } catch (error, stack) {
          vlog('session', 'notebook end failed: $error');
          debugPrintStack(stackTrace: stack);
          _muted = false;
          _setStatus(SessionStatus.error);
          return const NotebookTransitionResult.failure(
            'Your journal was saved, but the session could not be closed. '
            'Try leaving again.',
          );
        }
        closedNotebookId = notebookId;
      }
    }

    // The user said something in this notebook (now or in an earlier
    // session): the account is returning from here on, whatever the brief
    // request below does. Read before the history is dropped.
    final userSpoke = closedNotebookId != null &&
        _earlierConversation.any((turn) => turn.role == Speaker.user);

    _muted = false;
    _sessionStartedAt = null;
    _recalledThisSession.clear();
    _lumenSaidThisSession.clear();
    // EC-04: the conversation is over; its state record goes with it.
    final stateNotebookId = _activeNotebookId;
    if (_sessionStateStored && stateNotebookId != null) {
      unawaited(() async {
        try {
          await ref
              .read(conversationStateServiceProvider)
              .clear(stateNotebookId);
        } catch (error) {
          vlog('session', 'session state not cleared: $error');
        }
      }());
    }
    _sessionState = SessionState.empty;
    _sessionStateTurnIds.clear();
    _sessionStateStored = false;
    _activeNotebookId = null;
    _earlierCache.clear();
    _restoredNotebookId = null;
    _turnMachine.clearOffRecord();
    _turnMachine.offTheRecord = false;
    _turnMachine.holdAssistantOffRecord = false;
    _reopenAfterReconnect = false;
    _reopenOnActivation = false;
    _wentOffRecord = false;
    _savedAtOpen = {};
    _history.clear();
    _savedTurnIds.clear();
    _joiningTimer?.cancel();
    _joiningTimer = null;
    _joining = JoiningPhase.none;
    _lastTranscript = '';
    _lastMemoryQuery = null;
    _memoryCallsThisTurn = 0;
    _memoryUserTurnOpen = false;
    _setStatus(SessionStatus.idle);
    if (userSpoke) ref.read(openingPrepProvider).markReturning();
    if (closedNotebookId != null) _writeSessionCard(closedNotebookId);
    return NotebookTransitionResult.success(nothingSaved: nothingSaved);
  }

  /// Asks the runtime for the notebook's closing card (LM-15) without
  /// waiting for it: leaving is already done and never fails because of the
  /// card. A card that isn't written now is written the next time the
  /// notebook is left, or when the closing screen (LM-16) retries.
  void _writeSessionCard(String notebookId) {
    // "Latest" for the brief is the notebook that ENDED most recently, here
    // and in get_unfinished_work (20261118000500): this notebook's ended_at
    // was just set, so it is the latest, and catch-up never replaces the
    // brief written for it (nor clears its played_at).
    // The next session's brief is written from this notebook, in parallel
    // with the card; it never blocks or fails leaving. OpeningPrep reloads
    // the opening state either way, and keeps retrying a brief that failed
    // for a reason that can pass (Gemini's rate limit, a server error).
    unawaited(ref.read(openingPrepProvider).requestBrief(notebookId));
    unawaited(
      Future<SessionCard?>.sync(
        () => ref.read(sessionCardServiceProvider).close(notebookId),
      ).then(
        (card) => vlog(
          'session',
          'session card ${card == null ? 'skipped' : 'ready'} for $notebookId',
        ),
        onError: (Object error) => vlog(
          'session',
          'session card failed for $notebookId: ${error.runtimeType}'
              '${error is SessionCardException ? ' ${error.statusCode} ${error.code}' : ''}',
        ),
      ),
    );
  }
}

/// A connected, set-up Gemini session. Its [gate] passes signals through
/// once the session is activated.
/// A removal inside its undo window.
class _PendingRemoval {
  _PendingRemoval({
    required this.hidden,
    required this.service,
    required this.timer,
  });

  final HiddenEntity hidden;
  final MemoryControlService service;
  final Timer timer;
  final Completer<RemovalOutcome> done = Completer<RemovalOutcome>();
}

class _PreparedLive {
  _PreparedLive({
    required this.binding,
    required this.notebookId,
    required this.conversationSessionId,
    required this.live,
    required this.gate,
    required this.tokenExpiresAt,
  });

  final LiveSessionLease binding;
  final String notebookId;
  final String conversationSessionId;
  final GeminiLiveClient live;
  final LiveSignalGate gate;

  /// When [live]'s token stops working; a reconnect after that takes a
  /// fresh one.
  DateTime tokenExpiresAt;
}

/// How long a new notebook waits for Lumen to join before offering Retry.
final openingTimeoutProvider = Provider<Duration>(
  (ref) => const Duration(seconds: 10),
);

/// Makes the session's microphone; tests substitute a fake.
final micCaptureFactoryProvider = Provider<MicCapture Function()>(
  (ref) => EngineMicCapture.new,
);

/// How long after the last of the user's speech their turn counts as over
/// for the "mulling it over" cue: just past Gemini's 700 ms end-of-speech
/// silence. Tests shorten it.
final speechEndGraceProvider = Provider<Duration>(
  (ref) => const Duration(milliseconds: 900),
);

/// EC-01 spike: how sessions are rebuilt from saved context, or null to let
/// Gemini compress the window as before. Built from `--dart-define`s; tests
/// override it.
final contextRebuildConfigProvider = Provider<ContextRebuildConfig?>(
  (ref) => Env.contextRebuildEnabled
      ? ContextRebuildConfig.fromDefines(
          maxTurns: Env.contextRebuildMaxTurns,
          maxTokens: Env.contextRebuildMaxTokens,
        )
      : null,
);

/// Whether the platform removes Lumen's voice from the mic. Where it can't
/// say (no voice engine, as in tests), the mic is trusted as before.
final echoCancellationProvider = Provider<Future<bool> Function()>(
  (ref) => () async {
    try {
      return await VoiceEngine.instance.echoCancellation();
    } catch (_) {
      return true;
    }
  },
);

/// Makes the session's Gemini Live client; tests substitute a fake socket.
final liveClientFactoryProvider = Provider<
    GeminiLiveClient Function({
      required String sessionToken,
      required String model,
    })>(
  (ref) => ({required String sessionToken, required String model}) =>
      GeminiLiveClient(
        sessionToken: sessionToken,
        model: model,
        systemInstruction: geminiLiveSystemInstruction,
        voice: 'Aoede',
        tools: JournalNotifier.liveTools,
        // EC-01: the app rebuilds the session itself, so Gemini must not
        // compress (and silently drop) parts of the window.
        compressContext: ref.read(contextRebuildConfigProvider) == null,
      ),
);

/// One chat-pane row: a conversation turn, and whether it is still unfinished.
typedef TranscriptRow = ({ConversationTurn turn, bool pending});

/// See [JournalNotifier._forgottenThisRun]. One account's, so sign-out clears
/// it; it lives outside the notifier so that needs no journal.
final forgottenThisRunProvider = Provider<Set<String>>((ref) => <String>{});

final turnJournalServiceProvider = Provider<TurnJournalService>((ref) {
  return TurnJournalService();
});

final journalProvider = NotifierProvider<JournalNotifier, JournalState>(
  JournalNotifier.new,
);
