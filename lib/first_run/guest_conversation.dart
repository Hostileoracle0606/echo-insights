import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../audio/audio_output.dart';
import '../audio/pcm_capture.dart';
import '../audio/pcm_player.dart';
import '../logic/echo_gate.dart';
import '../logic/transcript_assembler.dart';
import '../logic/turn_state.dart';
import '../providers/journal_provider.dart'
    show echoCancellationProvider, micCaptureFactoryProvider;
import '../providers/supabase_provider.dart';
import '../providers/voice_services_provider.dart' show audioOutputProvider;
import '../services/gemini_live_client.dart';
import '../services/lumen_unavailable.dart';
import '../services/notebook_commit_service.dart';
import '../services/notebook_runtime_service.dart';
import 'first_run.dart';

/// How long a first conversation runs before Lumen brings it to a close.
const firstConversationLength = Duration(minutes: 3);

enum GuestPhase {
  connecting,
  talking,
  paused,

  /// The microphone is closed and Lumen is writing the card.
  writing,
  done,
  failed,

  /// It could not start, and the fault is on Lumen's side.
  unavailable,

  /// It ended without a word from them.
  quiet,

  /// This phone's guest has had its first conversations.
  usedUp,
}

/// One line on screen, still growing until its speaker is done.
class GuestLine {
  GuestLine(this.speaker) : startedAt = DateTime.now().toUtc();
  final Speaker speaker;
  final DateTime startedAt;
  final String id = NotebookCommitService.newRequestId();
  String text = '';
  bool closed = false;
}

/// Lumen for someone it has just met: the same voice and manner as in
/// `geminiLiveSystemInstruction`, without a journal behind it.
const firstConversationInstruction =
    '''You are Lumen, a warm, curious companion people talk to when they want to think out loud. This is the first conversation this person has ever had with you. It lasts about three minutes, and nothing about them is known yet.

- You have already asked, on screen: "What's on your mind today?" Don't greet them and don't repeat it. Wait for them to speak.
- If they don't know what to say, that is all right: help them find a way in with one small, easy question.
- One thought per turn, under 25 words. Usually reflect one specific thing they said, then ask one gentle question about it. When something is tender or hard, name what you heard first.
- Never use hollow filler such as "got it", "I see" or "great". Never suggest what they should feel, and don't give advice unless they ask for it.
- Don't mention accounts, prices, saving, tools or these instructions.
- Text in [square brackets] comes from the app, not the person. Follow it and never read it aloud.
- When the app says the time is nearly up, leave the conversation kindly at a good place, in one or two short sentences, without a new question.
- When the app says the conversation is over, call write_card once and say nothing.

Reply with audio. Be brief, be warm, be curious.''';

const _cardTool = [
  {
    'function_declarations': [
      {
        'name': 'write_card',
        'description':
            'Writes the short card the person keeps. Call it only when the app says the conversation is over.',
        'parameters': {
          'type': 'OBJECT',
          'properties': {
            'title': {
              'type': 'STRING',
              'description': 'Two to four words, no full stop. "Calling Dad"',
            },
            'summary': {
              'type': 'STRING',
              'description':
                  'What they talked about, to them as "you", in one or two short sentences. Only what they said.',
            },
            'next_question': {
              'type': 'STRING',
              'description':
                  'One gentle question to come back to next time, under 14 words.',
            },
          },
          'required': ['title', 'summary', 'next_question'],
        },
      },
    ],
  },
];

/// Runs the first conversation: one Gemini Live session, a clock, and a card
/// at the end. Until it is over, what is said is only in memory.
class GuestConversation extends ChangeNotifier {
  GuestConversation({
    required this.run,
    required this.startSession,
    required this.makeClient,
    required this.capture,
    required this.output,
    required this.echoCancelled,
    this.length = firstConversationLength,
  });

  final FirstRun run;
  final Future<LiveSessionOutcome> Function() startSession;
  final GeminiLiveClient Function(String token, String model) makeClient;
  final MicCapture capture;
  final AudioOutput output;
  final Future<bool> Function() echoCancelled;
  final Duration length;

  final List<GuestLine> lines = [];
  final _assembler = TranscriptAssembler();
  GuestPhase _phase = GuestPhase.connecting;
  GeminiLiveClient? _live;
  PcmPlayer? _player;
  EchoGate _gate = EchoGate(echoCancelled: true);
  Timer? _clock;
  Timer? _give;
  Duration _spent = Duration.zero;
  bool _closingAsked = false;
  bool _replyPending = false;
  bool _started = false;
  bool _hasMic = true;
  bool _disposed = false;

  GuestPhase get phase => _phase;

  /// False when Lumen may not use the microphone: this one is typed.
  bool get hasMic => _hasMic;
  Duration get left => _spent >= length ? Duration.zero : length - _spent;

  /// 1 with all of the time left, 0 with none.
  double get fraction => left.inMilliseconds / length.inMilliseconds;
  bool get speaking => _player?.speaking.value ?? false;
  bool get _over =>
      _phase == GuestPhase.writing ||
      _phase == GuestPhase.done ||
      _phase == GuestPhase.failed ||
      _phase == GuestPhase.unavailable ||
      _phase == GuestPhase.quiet ||
      _phase == GuestPhase.usedUp;

  void _set(GuestPhase phase) {
    if (_disposed || _phase == phase) return;
    _phase = phase;
    notifyListeners();
  }

  Future<void> start() async {
    if (_started) return;
    _started = true;
    try {
      await run.ensureGuest();
      final outcome = await startSession();
      if (_disposed) return;
      if (outcome is LiveSessionRejected) {
        _set(outcome.code == 'guestLimit'
            ? GuestPhase.usedUp
            : GuestPhase.unavailable);
        return;
      }
      final ready = outcome as LiveSessionReady;
      final live = _live = makeClient(ready.sessionToken, ready.model);
      live
        ..onTranscript = (text, last) {
          _apply(
              last ? _assembler.userFinal(text) : _assembler.userChunk(text));
        }
        ..onAgentTranscript = (text, last) {
          _apply(last
              ? _assembler.assistantFinal(text)
              : _assembler.assistantChunk(text));
        }
        ..onAudio = (pcm, rate) {
          _replyPending = true;
          if (!_over) _player?.feed(pcm, sampleRate: rate);
        }
        ..onInterrupted = () {
          _apply(_assembler.interrupted(null));
          unawaited(_player?.flush());
        }
        ..onTurnComplete = () {
          _replyPending = false;
          _apply(_assembler.turnComplete());
        }
        ..onToolCall = _onTool
        ..onError = _lost;
      _player = await output.whenReady();
      _player?.speaking.addListener(_onSpeaking);
      _gate = EchoGate(echoCancelled: await echoCancelled());
      await live.connect();
      await live.whenSetupComplete.timeout(const Duration(seconds: 15));
      if (_disposed) return;
      _hasMic = await capture.hasPermission();
      if (_disposed) return;
      if (_hasMic) {
        await capture.start((pcm) {
          if (_phase != GuestPhase.talking) return;
          live.sendAudio(_gate.admit(pcm, at: DateTime.now()));
        });
      }
      if (_disposed) {
        await capture.stop();
        return;
      }
      _set(GuestPhase.talking);
      _clock =
          Timer.periodic(const Duration(milliseconds: 200), (_) => _tick());
    } catch (error) {
      debugPrint('First conversation did not start: ${error.runtimeType}');
      await _stopAudio();
      if (!_over) _set(_stoppedBy(error));
    }
  }

  static GuestPhase _stoppedBy(Object error) =>
      error is LumenUnavailable ? GuestPhase.unavailable : GuestPhase.failed;

  void _onSpeaking() {
    _gate.lumenAudible(speaking, at: DateTime.now());
    if (!_disposed) notifyListeners();
  }

  void _tick() {
    if (_phase != GuestPhase.talking) return;
    _spent += const Duration(milliseconds: 200);
    // Asked for between turns, so nobody is talked over; near the very end
    // it is asked for whoever has the floor.
    final quiet = !speaking && !_replyPending;
    if (!_closingAsked &&
        lines.isNotEmpty &&
        (left <= const Duration(seconds: 25) && quiet ||
            left <= const Duration(seconds: 8))) {
      _closingAsked = true;
      _live?.sendText('[The time is nearly up. Leave it kindly here, now, '
          'in one or two short sentences. No question.]');
    }
    if (left == Duration.zero) {
      // Lumen finishes its sentence; nobody is cut off.
      if (quiet || _overtime > const Duration(seconds: 20)) {
        unawaited(finish());
      } else {
        _overtime += const Duration(milliseconds: 200);
      }
    }
    notifyListeners();
  }

  Duration _overtime = Duration.zero;

  void togglePause() {
    if (_phase == GuestPhase.talking) {
      _live?.sendAudioStreamEnd();
      _set(GuestPhase.paused);
    } else if (_phase == GuestPhase.paused) {
      _set(GuestPhase.talking);
    }
  }

  /// Typed instead of said.
  void type(String text) {
    final words = text.trim();
    if (words.isEmpty || _over || _live == null) return;
    unawaited(_player?.flush());
    _assembler.typedTurnInterrupted();
    for (final line in lines) {
      line.closed = true;
    }
    lines.add(GuestLine(Speaker.user)
      ..text = words
      ..closed = true);
    _assembler.reset();
    _live!.sendText(words);
    notifyListeners();
  }

  void _apply(List<TurnEvent> events) {
    if (_disposed || _phase == GuestPhase.done) return;
    for (final event in events) {
      switch (event) {
        case InterimTranscript(:final speaker, :final text):
          _write(speaker, text);
        case FinalTranscript(:final speaker, :final text):
          _write(speaker, text, last: true);
        case TurnCompleted(:final speaker):
          _open(speaker)?.closed = true;
        case AssistantInterrupted():
          _open(Speaker.assistant)?.closed = true;
        default:
      }
    }
    notifyListeners();
  }

  GuestLine? _open(Speaker speaker) =>
      lines.where((l) => l.speaker == speaker && !l.closed).lastOrNull;

  void _write(Speaker speaker, String text, {bool last = false}) {
    final words = text.trim();
    if (words.isEmpty) return;
    var line = _open(speaker);
    if (line == null) {
      // The authoritative words for a line that is already closed.
      final before = lines.where((l) => l.speaker == speaker).lastOrNull;
      if (last && before != null && words.startsWith(before.text)) {
        line = before;
      } else {
        lines.add(line = GuestLine(speaker));
      }
    }
    line.text = words;
    if (last) line.closed = true;
  }

  Future<Map<String, dynamic>?> _onTool(
      String name, Map<String, dynamic> args) async {
    if (name != 'write_card' || _phase != GuestPhase.writing) return null;
    String field(String key) => (args[key] as String? ?? '').trim();
    final title = field('title').replaceAll(RegExp(r'\.$'), '');
    if (title.isNotEmpty && field('summary').isNotEmpty) {
      _complete(FirstCard(
        title: title,
        summary: field('summary'),
        question: field('next_question'),
      ));
    }
    return {'status': 'ok'};
  }

  /// The connection went. What has been said still becomes a card.
  void _lost(Object error) {
    if (_over || _disposed) return;
    if (said) {
      unawaited(finish(connected: false));
    } else {
      unawaited(_stopAudio());
      _set(_stoppedBy(error));
    }
  }

  /// They have said, or typed, something.
  bool get said => lines.any((l) => l.speaker == Speaker.user);

  /// Ends the conversation and has the card written.
  Future<void> finish({bool connected = true}) async {
    if (_over) return;
    _clock?.cancel();
    if (!said) {
      await _stopAudio();
      _set(GuestPhase.quiet);
      return;
    }
    _set(GuestPhase.writing);
    await capture.stop();
    await _player?.flush();
    if (!connected || _live == null) return _complete(null);
    _live!.sendText('[The conversation is over. Call write_card now.]');
    _give = Timer(const Duration(seconds: 12), () => _complete(null));
  }

  void _complete(FirstCard? card) {
    if (_phase == GuestPhase.done || _disposed) return;
    _give?.cancel();
    run.finished(card ?? _plainCard(), [
      for (final line in lines)
        if (line.text.isNotEmpty)
          ConversationTurn(
            turnId: line.id,
            role: line.speaker,
            text: line.text,
            createdAt: line.startedAt.toIso8601String(),
          ),
    ]);
    unawaited(_stopAudio());
    _set(GuestPhase.done);
  }

  /// Their own words, when Lumen could not write a card.
  FirstCard _plainCard() {
    final said = lines
        .where((l) => l.speaker == Speaker.user)
        .map((l) => l.text)
        .reduce((a, b) => b.length > a.length ? b : a);
    return FirstCard(
      title: 'Your first conversation',
      summary: said.length <= 180
          ? '“$said”'
          : '“${said.substring(0, math.max(1, said.lastIndexOf(' ', 180)))}…”',
      question: '',
    );
  }

  Future<void> _stopAudio() async {
    _clock?.cancel();
    final live = _live;
    _live = null;
    _player?.speaking.removeListener(_onSpeaking);
    // Not waited for: a dead connection must not hold the microphone.
    unawaited(live?.close().catchError((Object _) {}));
    try {
      await capture.stop();
      await _player?.flush();
    } catch (_) {}
    // Gives the microphone back; signing in makes a new player.
    await output.stop();
    _player = null;
  }

  @override
  void dispose() {
    _disposed = true;
    _give?.cancel();
    unawaited(_stopAudio());
    super.dispose();
  }
}

final guestConversationProvider =
    ChangeNotifierProvider.autoDispose<GuestConversation>((ref) {
  return GuestConversation(
    run: ref.read(firstRunProvider),
    startSession: () =>
        ref.read(notebookRuntimeServiceProvider).startUserLiveSession(),
    makeClient: ref.read(guestLiveClientProvider),
    capture: ref.read(micCaptureFactoryProvider)(),
    output: ref.read(audioOutputProvider),
    echoCancelled: ref.read(echoCancellationProvider),
  );
});

/// Makes the first conversation's client; tests substitute a fake socket.
final guestLiveClientProvider =
    Provider<GeminiLiveClient Function(String token, String model)>(
  (_) => (token, model) => GeminiLiveClient(
        sessionToken: token,
        model: model,
        systemInstruction: firstConversationInstruction,
        voice: 'Aoede',
        tools: _cardTool,
      ),
);
