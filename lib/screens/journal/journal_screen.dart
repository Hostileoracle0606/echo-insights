import 'dart:async';
import 'dart:ui' show ImageFilter, lerpDouble;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../crypto_ui/key_gate.dart';
import '../../logic/entity_highlighter.dart';
import '../../logic/turn_state.dart' show Speaker, TurnInput;
import '../../models/entity.dart';
import '../../providers/journal_provider.dart';
import '../../providers/privacy_screen_provider.dart';
import '../../providers/quiet_mode_provider.dart';
import '../../providers/session_provider.dart';
import '../../security/app_lock.dart' show AppLockStatus;
import '../../security/app_lock_provider.dart';
import '../../theme/lumen_colors.dart';
import '../../theme/lumen_text.dart';
import '../setup/prepare_for_conversation.dart';
import 'composer.dart';
import 'entity_note_sheet.dart';
import 'first_starters.dart';
import 'graph_canvas.dart';
import 'graph_drawer.dart';
import 'journal_top_bar.dart';
import 'lumen_joining.dart';
import 'off_the_record_indicator.dart';
import 'transcript_page.dart';
import 'voice_dock.dart';

class JournalScreen extends ConsumerStatefulWidget {
  final String? notebookId;
  // When true, starts a live voice session as soon as the notebook (freshly
  // created via the dashboard's "New notebook" button) has finished loading.
  final bool autoStart;

  /// Opened off the record (chosen before starting, LM-50).
  final bool offTheRecord;

  // When true (`?compose=true`, Type on the closing card), opens the
  // composer once the notebook has loaded.
  final bool compose;

  const JournalScreen({
    super.key,
    this.notebookId,
    this.autoStart = false,
    this.offTheRecord = false,
    this.compose = false,
  });

  @override
  ConsumerState<JournalScreen> createState() => _JournalScreenState();
}

class _JournalScreenState extends ConsumerState<JournalScreen>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  // Graph or transcript behind the dock. The dock's outer buttons flip it;
  // [_page] runs the page transition between them (0 graph → 1 transcript).
  // A notebook opens on its transcript, already in place.
  JournalView _view = JournalView.transcript;
  late final AnimationController _page = AnimationController(
    value: 1,
    vsync: this,
    duration: const Duration(milliseconds: 580),
    reverseDuration: const Duration(milliseconds: 420),
  );
  // The page's slide curve, built once: a CurvedAnimation registers a status
  // listener on [_page], so it must be disposed rather than rebuilt per frame.
  late final CurvedAnimation _slide = CurvedAnimation(
    parent: _page,
    curve: const Interval(60 / 580, 1, curve: Cubic(0.2, 0.9, 0.1, 1)),
    reverseCurve: Curves.easeInCubic,
  );
  bool _leaving = false;

  // The composer fills the pill while the user types; the mic stays paused
  // until its own mic button switches back to voice.
  bool _composing = false;

  // Highlight terms, rebuilt only when the graph's entity map changes.
  Map<String, Entity>? _termsSource;
  List<HighlightTerm> _terms = const [];

  // Drives the graph sidepane (opened from the top-bar hamburger).
  final _scaffoldKey = GlobalKey<ScaffoldState>();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Start the "have they seen Who hears you" read now, so the first mic tap
    // finds the answer ready instead of waiting on the network.
    ref.read(privacyScreenSeenProvider);
    _scheduleNotebookEntry();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _slide.dispose();
    _page.dispose();
    super.dispose();
  }

  // The mic can't record in the background, and iOS suspends the socket
  // there: pause, and let the user resume on return (the connection comes
  // back by resumption handle if it lapsed).
  @override
  void didChangeAppLifecycleState(AppLifecycleState lifecycle) {
    switch (lifecycle) {
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
        unawaited(ref.read(journalProvider.notifier).pauseMic());
      case AppLifecycleState.resumed:
      case AppLifecycleState.inactive:
      case AppLifecycleState.detached:
        break;
    }
  }

  @override
  void didUpdateWidget(covariant JournalScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.notebookId != widget.notebookId ||
        oldWidget.autoStart != widget.autoStart ||
        oldWidget.compose != widget.compose) {
      // Another notebook is asked about its key afresh.
      if (oldWidget.notebookId != widget.notebookId) _askedForKeys = false;
      _scheduleNotebookEntry();
    }
  }

  bool _askedForKeys = false;

  void _scheduleNotebookEntry() {
    final id = widget.notebookId;
    if (id == null) return;
    final autoStart = widget.autoStart;
    final compose = widget.compose;
    // Provider state cannot be mutated during initState/build. The provider
    // owns the whole transition so loading and optional startup cannot race.
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted || widget.notebookId != id) return;
      // A new phone with no key: ask for the recovery phrase before the
      // sealed notebook is read, not after it fails.
      await restoreIfNeeded(context, ref, scope: id);
      if (!mounted || widget.notebookId != id) return;
      final notifier = ref.read(journalProvider.notifier);
      // Anything that starts a conversation gets the same first-time screen
      // as the mic: Lumen opening a new notebook, and Talk and Type. Closing
      // it opens the notebook without starting. Asked once however it comes.
      bool? gate;
      Future<bool> firstTime() async => gate ??= await _ready();
      final result = await notifier.enterNotebook(
        id,
        autoStart: autoStart,
        // Closing cancels the start, not the choice: the session stays off
        // the record if the user then starts it by hand.
        offTheRecord: widget.offTheRecord,
        beforeOpening: firstTime,
      );
      if (!mounted || widget.notebookId != id) return;
      if (result.needsKeys && !_askedForKeys) {
        // The check said the keys were here but a row still needed one
        // (restore not done, or another account's keys): ask once and, if the
        // phrase is entered, try again. A cancel was remembered for this
        // notebook, so it falls through to the message below.
        _askedForKeys = true;
        final outcome = await restoreIfNeeded(context, ref, scope: id);
        if (outcome == RestoreOutcome.restored &&
            mounted &&
            widget.notebookId == id) {
          _scheduleNotebookEntry();
          return;
        }
      }
      if (result.succeeded) {
        if ((autoStart || compose) && await firstTime() && mounted) {
          await _keepGoing(compose: compose);
        }
        return;
      }
      // Lumen failing to join has its own banner with Retry.
      if (ref.read(joiningPhaseProvider) != JoiningPhase.none) return;
      _showTransitionError(result);
    });
  }

  /// Talk or Type from the closing card. A notebook with an earlier
  /// conversation opens quietly, so the session starts here; typing needs
  /// one to send into, and the composer then pauses the mic.
  Future<void> _keepGoing({required bool compose}) async {
    if (ref.read(sessionStatusProvider) == SessionStatus.idle &&
        ref.read(joiningPhaseProvider) == JoiningPhase.none) {
      final started = await ref.read(journalProvider.notifier).startSession();
      if (!mounted) return;
      if (!started.succeeded) {
        _showTransitionError(started);
        return;
      }
    }
    if (compose && mounted) _openComposer();
  }

  // Sidepane row tap: close the drawer, then open the entity note sheet over
  // the screen. Uses the State's (stable) context, not the drawer subtree's.
  void _openEntity(String entityId) {
    _scaffoldKey.currentState?.closeDrawer();
    showEntityNoteSheet(context, entityId);
  }

  /// Everything a conversation needs ([prepareForConversation]). True to go
  /// on, and only while this screen is still here to start one.
  Future<bool> _ready() async =>
      await prepareForConversation(context, ref,
          stillWanted: () => mounted && !_leaving,
          onBackToHome: () => _leave(toDashboard: true)) &&
      mounted;

  Future<void> _toggleMic(SessionStatus status) async {
    // The tap registers before any network work: a light tick now, and the
    // dock morphs to "Lumen · Connecting" in the same frame.
    unawaited(HapticFeedback.lightImpact());
    // The mic starts, pauses and resumes; only End ends the session.
    final notifier = ref.read(journalProvider.notifier);
    final NotebookTransitionResult result;
    switch (status) {
      case SessionStatus.idle:
      case SessionStatus.error:
        if (!await _ready()) return;
        result = await notifier.startSession();
      case SessionStatus.live:
        await notifier.pauseMic();
        return;
      case SessionStatus.paused:
        result = await notifier.resumeMic();
      case SessionStatus.connecting:
      case SessionStatus.ending:
        return;
    }
    if (mounted && !result.succeeded) _showTransitionError(result);
  }

  Future<void> _retryJoining() async {
    unawaited(HapticFeedback.lightImpact());
    await ref.read(journalProvider.notifier).retryJoining();
  }

  void _openComposer() {
    unawaited(HapticFeedback.selectionClick());
    setState(() => _composing = true);
    unawaited(ref.read(journalProvider.notifier).pauseMic());
  }

  Future<void> _closeComposer() async {
    unawaited(HapticFeedback.lightImpact());
    setState(() => _composing = false);
    await _resumeVoice();
  }

  Future<void> _resumeVoice() async {
    final result = await ref.read(journalProvider.notifier).resumeMic();
    if (mounted && !result.succeeded) _showTransitionError(result);
  }

  bool _sendTyped(String text) {
    final sent = ref.read(journalProvider.notifier).sendTypedTurn(text);
    if (sent) unawaited(HapticFeedback.lightImpact());
    return sent;
  }

  /// A starter is waiting for the mic to pause.
  bool _sendingStarter = false;

  /// On screen, with the app lock open and its shield down.
  bool get _inFront {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    final lock = ref.read(appLockProvider);
    return (lifecycle == null || lifecycle == AppLifecycleState.resumed) &&
        lock.status == AppLockStatus.unlocked &&
        !lock.shielded;
  }

  /// A first-conversation starter: typed for the person, with the mic paused
  /// as the composer pauses it, and sent once the pause has taken effect, so
  /// Gemini hears the audio end first. Nothing is left to type, so the mic
  /// comes straight back, sent or not, and Lumen goes on listening; unless
  /// the composer has been opened meanwhile. Left or locked by then, nothing
  /// is sent and the mic stays paused.
  Future<void> _sendStarter(String text) async {
    if (_sendingStarter || !ref.read(firstStartersVisibleProvider)) return;
    _sendingStarter = true;
    final notebook = widget.notebookId;
    try {
      await ref.read(journalProvider.notifier).pauseMic();
      // Gone, or leaving: nothing is said for them.
      if (!mounted || _leaving || widget.notebookId != notebook) return;
      if (!_inFront) return;
      if (!_sendTyped(text)) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('That could not be sent. Try again.')),
        );
      }
      if (!_composing) await _resumeVoice();
    } finally {
      _sendingStarter = false;
    }
  }

  void _setView(JournalView view) {
    if (view == _view) return;
    unawaited(HapticFeedback.selectionClick());
    setState(() => _view = view);
    if (view == JournalView.transcript) {
      _page.forward();
    } else {
      _page.reverse();
    }
  }

  List<HighlightTerm> _termsFor(Map<String, Entity> entities) {
    if (!identical(entities, _termsSource)) {
      _termsSource = entities;
      _terms = termsForEntities(entities.values);
    }
    return _terms;
  }

  /// Leaving lands on the conversation's closing card (LM-16); the
  /// dashboard is one tap from there. [toDashboard] goes straight to it.
  Future<void> _leave({bool toDashboard = false}) async {
    if (_leaving) return;
    setState(() => _leaving = true);
    // Returns once the live transport is closed; the last writes and the
    // final card finish behind the card screen, which shows the draft. An
    // off-the-record visit with nothing saved returns when it is over.
    final result =
        await ref.read(journalProvider.notifier).leaveNotebookForCard();
    if (!mounted) return;
    if (result.succeeded) {
      if (result.nothingSaved) {
        // Off the record and nothing kept: no closing card to show.
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Nothing saved')),
        );
        context.go('/dashboard');
        return;
      }
      final id = widget.notebookId;
      context
          .go(toDashboard || id == null ? '/dashboard' : '/notebook/$id/card');
      return;
    }
    setState(() => _leaving = false);
    _showTransitionError(result);
  }

  void _toggleOffTheRecord(bool on) {
    unawaited(HapticFeedback.selectionClick());
    // Read before the switch moves, so the note describes what was saved.
    final earlierSaved = ref.read(hasSavedTurnsProvider);
    ref.read(journalProvider.notifier).setOffTheRecord(!on);
    final note = on
        ? onTheRecordNote
        : 'Off the record. ${offTheRecordNote(earlierSaved: earlierSaved)}';
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(note)));
  }

  void _showTransitionError(NotebookTransitionResult result) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(result.message ?? 'The notebook transition failed.'),
      ),
    );
  }

  // Map the session lifecycle onto dock modes. Connecting reads as "thinking"
  // (booting up); a live session reads as "speaking" while Lumen's audio is
  // still playing (the player's clock, not chunk arrival), "thinking" until
  // Lumen's opening has been heard, and "listening" the rest of the time;
  // everything else collapses to the static idle pill.
  DockMode _dockMode(
    SessionStatus status,
    bool agentSpeaking,
    bool openingInProgress,
  ) {
    switch (status) {
      case SessionStatus.connecting:
        // A new notebook plays Lumen's greeting while the socket connects;
        // continuing one, the mic is already recording.
        if (agentSpeaking) return DockMode.speaking;
        return openingInProgress ? DockMode.thinking : DockMode.listening;
      case SessionStatus.live:
        if (agentSpeaking) return DockMode.speaking;
        // Live but Lumen's opening hasn't played yet: the mic is gated, so
        // "listening" would be a lie — keep the booting-up state.
        if (openingInProgress) return DockMode.thinking;
        return DockMode.listening;
      case SessionStatus.paused:
      case SessionStatus.idle:
      case SessionStatus.ending:
      case SessionStatus.error:
        return DockMode.idle;
    }
  }

  // The provider keeps role/text rows in spoken order. Anything the user said
  // is a "you" turn, everything else is Lumen. Unfinished utterances render as
  // pending in their own slot.
  TranscriptTurn _toTurn(TranscriptRow row) => TranscriptTurn(
        row.turn.role == Speaker.user ? DockSpeaker.you : DockSpeaker.lumen,
        row.turn.text,
        id: row.turn.turnId,
        pending: row.pending,
        at: DateTime.tryParse(row.turn.startedAt),
        typed: row.turn.input == TurnInput.typed,
      );

  // The graph recedes as the page rises: it shrinks a touch, blurs and fades
  // over the first 420ms, and stops ticking once fully covered.
  Widget _graphLayer(Widget graph) {
    return AnimatedBuilder(
      animation: _page,
      child: graph,
      builder: (context, child) {
        final t = Curves.easeOut.transform(
          const Interval(0, 420 / 580).transform(_page.value),
        );
        final covered = _page.value >= 1;
        return TickerMode(
          enabled: !covered,
          child: Offstage(
            offstage: covered,
            child: IgnorePointer(
              ignoring: t > 0,
              child: Opacity(
                opacity: 1 - t,
                child: Transform.scale(
                  scale: 1 - 0.06 * t,
                  child: ImageFiltered(
                    enabled: t > 0 && t < 1,
                    imageFilter: ImageFilter.blur(sigmaX: 6 * t, sigmaY: 6 * t),
                    child: child,
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  // The transcript rises from under the dock like a page turned up: a
  // decelerating slide with its top corners squaring off as it lands.
  Widget _transcriptLayer(Widget page) {
    final slide = _slide;
    return AnimatedBuilder(
      animation: _page,
      child: page,
      builder: (context, child) {
        if (_page.isDismissed) return const SizedBox.shrink();
        final colors = context.lumenColors;
        final radius = lerpDouble(28, 0, slide.value)!;
        return FractionalTranslation(
          translation: Offset(0, 1 - slide.value),
          child: DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.vertical(top: Radius.circular(radius)),
              boxShadow: [
                BoxShadow(
                  color: colors.ink.withValues(alpha: 0.16 * (1 - slide.value)),
                  blurRadius: 50,
                  offset: const Offset(0, -18),
                ),
              ],
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.vertical(top: Radius.circular(radius)),
              child: ColoredBox(color: colors.paper, child: child),
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(journalProvider);
    final status = ref.watch(sessionStatusProvider);
    final liveUser = ref.watch(liveUserTextProvider);
    final liveAgent = ref.watch(liveAgentTextProvider);
    final extracting = ref.watch(extractingProvider);
    final openingInProgress = ref.watch(openingInProgressProvider);
    final activity = ref.watch(upsertActivityProvider);
    final muted = ref.watch(mutedProvider);
    final quietSilenced = !ref.watch(quietPlaybackAllowedProvider);
    final agentSpeaking = ref.watch(agentSpeakingProvider);
    final reconnecting = ref.watch(reconnectingProvider);
    final awaitingReply = ref.watch(awaitingReplyProvider);
    final joining = ref.watch(joiningPhaseProvider);
    final offTheRecord = ref.watch(offTheRecordProvider);
    final earlierSaved = ref.watch(hasSavedTurnsProvider);
    final starters = ref.watch(firstStartersVisibleProvider);
    final turns =
        ref.watch(transcriptRowsProvider).map(_toTurn).toList(growable: false);
    final terms = _termsFor(state.entities);
    final liveSpeaker = agentSpeaking || openingInProgress || awaitingReply
        ? DockSpeaker.lumen
        : status == SessionStatus.live
            ? DockSpeaker.you
            : null;
    final insets = MediaQuery.paddingOf(context);
    // Typing needs a session to send into; it ends when the session does.
    final typeable =
        status == SessionStatus.live || status == SessionStatus.paused;
    ref.listen(sessionStatusProvider, (_, next) {
      if (_composing &&
          next != SessionStatus.live &&
          next != SessionStatus.paused) {
        setState(() => _composing = false);
      }
    });
    final composing = _composing && typeable;
    // The keyboard lifts only the pill; the graph and the page stay put.
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final dockBottom = keyboard > 0 ? keyboard + 8 : insets.bottom + 28;
    final relationCount =
        state.relations.values.where((relation) => relation.isActive).length;

    // In graph view the back gesture returns to the transcript first.
    return PopScope(
      canPop: _view == JournalView.transcript,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _setView(JournalView.transcript);
      },
      child: Scaffold(
        key: _scaffoldKey,
        resizeToAvoidBottomInset: false,
        drawer: GraphDrawer(onEntityTap: _openEntity),
        body: Stack(
          fit: StackFit.expand,
          children: [
            _graphLayer(GraphCanvas(state: state)),
            _transcriptLayer(
              TranscriptPage(
                turns: turns,
                terms: terms,
                entrance: _page,
                liveSpeaker: liveSpeaker,
                lumenMulling: awaitingReply,
                footer: starters ? FirstStarters(onSend: _sendStarter) : null,
                topInset: insets.top + 68 + (offTheRecord ? 64 : 0),
                // Dock (~108) + its lift + a breath.
                bottomInset: dockBottom + 108 + 8,
              ),
            ),
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: SafeArea(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                  child: JournalTopBar(
                    entityCount: state.entities.length,
                    relationCount: relationCount,
                    onMenuTap: () => _scaffoldKey.currentState?.openDrawer(),
                    onHomeTap: _leaving ? null : _leave,
                    muted: muted,
                    onMuteTap: () =>
                        ref.read(journalProvider.notifier).toggleMute(),
                    offTheRecord: offTheRecord,
                    onOffTheRecordTap: () => _toggleOffTheRecord(offTheRecord),
                  ),
                ),
              ),
            ),
            // Stacked, so the two can't overlap at any text size. The
            // indicator is over both views: the user always knows nothing is
            // being kept.
            if (offTheRecord || quietSilenced)
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: SafeArea(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 64, 16, 0),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (offTheRecord)
                          OffTheRecordIndicator(earlierSaved: earlierSaved),
                        if (offTheRecord && quietSilenced)
                          const SizedBox(height: 8),
                        if (quietSilenced)
                          SizedBox(
                            width: double.infinity,
                            child: Text(
                              'Quiet mode: connect headphones to hear Lumen',
                              key: const Key('quietModeNote'),
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontFamily: LumenText.sansFontFamily,
                                fontSize: 12,
                                color: context.lumenColors.mutedForeground,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            Positioned(
              bottom: keyboard,
              left: 0,
              right: 0,
              child: SafeArea(
                bottom: keyboard == 0,
                child: Padding(
                  padding: EdgeInsets.only(bottom: keyboard > 0 ? 8 : 28),
                  child: Align(
                    alignment: Alignment.bottomCenter,
                    child: VoiceDock(
                      // Lumen answering a typed turn still holds the floor,
                      // though the mic is paused.
                      mode: composing && agentSpeaking
                          ? DockMode.speaking
                          : _dockMode(status, agentSpeaking, openingInProgress),
                      liveUser: liveUser,
                      liveAgent: liveAgent,
                      extracting: extracting,
                      openingInProgress: openingInProgress,
                      // Typing is not a paused session.
                      paused: status == SessionStatus.paused && !composing,
                      reconnecting: reconnecting,
                      awaitingReply: awaitingReply,
                      // Upserts are graph news: the chip shows only there.
                      activity: _view == JournalView.graph ? activity : null,
                      view: _view,
                      terms: terms,
                      onMicTap: () => _toggleMic(status),
                      onViewChanged: _setView,
                      onTypeTap: typeable ? _openComposer : null,
                      composer: composing
                          ? Composer(
                              onSend: _sendTyped,
                              onVoiceTap: _closeComposer,
                              onViewChanged: _setView,
                              view: _view,
                            )
                          : null,
                    ),
                  ),
                ),
              ),
            ),
            if (joining == JoiningPhase.failed)
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: SafeArea(
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(
                      16,
                      68 + (offTheRecord ? 64 : 0),
                      16,
                      0,
                    ),
                    child: LumenJoinFailedBanner(
                      onRetry: _retryJoining,
                      onOpenWithoutVoice: () => unawaited(
                        ref.read(journalProvider.notifier).openWithoutVoice(),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
