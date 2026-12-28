// The first conversation, before there is an account: three minutes, a card,
// and nothing written anywhere.
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/audio/audio_output.dart';
import 'package:lumen/audio/pcm_capture.dart';
import 'package:lumen/audio/pcm_player.dart';
import 'package:lumen/first_run/first_run.dart';
import 'package:lumen/first_run/guest_conversation.dart';
import 'package:lumen/logic/turn_state.dart';
import 'package:lumen/services/gemini_live_client.dart';
import 'package:lumen/services/notebook_runtime_service.dart';

import '../support/fake_live_socket.dart';

class _Run extends FirstRun {
  _Run() : super(null);
  int guests = 0;
  @override
  Future<void> ensureGuest() async => guests++;
}

class _Mic implements MicCapture {
  _Mic(this.allowed);
  final bool allowed;
  void Function(Uint8List)? onChunk;
  int stops = 0;
  @override
  Future<bool> hasPermission() async => allowed;
  @override
  Future<void> start(void Function(Uint8List pcm16) onChunk) async =>
      this.onChunk = onChunk;
  @override
  Future<void> stop() async => stops++;
}

class _Silent implements AudioOutput {
  int stops = 0;
  @override
  Future<PcmPlayer?> whenReady(
          {Duration timeout = const Duration(seconds: 5)}) async =>
      null;
  @override
  Future<void> stop() async => stops++;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Talk {
  _Talk(this.async,
      {LiveSessionOutcome? outcome,
      Duration? length,
      bool allowed = true,
      bool answers = true})
      : mic = _Mic(allowed) {
    talk = GuestConversation(
      run: run,
      startSession: () async =>
          outcome ??
          LiveSessionReady(
              sessionToken: 't', expiresAt: DateTime(2030), model: 'm'),
      makeClient: (token, model) => GeminiLiveClient(
        sessionToken: token,
        model: model,
        systemInstruction: firstConversationInstruction,
        voice: 'Aoede',
        tools: const [],
        channelFactory: (uri) => socket = FakeLiveSocket(uri),
      ),
      capture: mic,
      output: speaker,
      echoCancelled: () async => true,
      length: length ?? firstConversationLength,
    );
    talk.start();
    async.flushMicrotasks();
    if (outcome == null && answers) serve({'setupComplete': <String, dynamic>{}});
  }

  final FakeAsync async;
  final run = _Run();
  final _Mic mic;
  final speaker = _Silent();
  late final GuestConversation talk;
  FakeLiveSocket? socket;

  void serve(Map<String, dynamic> message) {
    socket!.serverSends(message);
    async.flushMicrotasks();
  }

  void said(String words) => serve({
        'serverContent': {
          'inputTranscription': {'text': words},
        }
      });
  void answered(String words) {
    serve({
      'serverContent': {
        'outputTranscription': {'text': words},
      }
    });
    serve({
      'serverContent': {'turnComplete': true}
    });
  }

  void writesCard() => serve({
        'toolCall': {
          'functionCalls': [
            {
              'id': '1',
              'name': 'write_card',
              'args': {
                'title': 'Calling Dad.',
                'summary': 'You miss him.',
                'next_question': 'What would you say first?',
              },
            }
          ]
        }
      });

  String get sent => socket!.sent.map((m) => '$m').join('\n');
}

void main() {
  void talking(void Function(_Talk) body, {Duration? length}) =>
      fakeAsync((async) => body(_Talk(async, length: length)));

  test('what is said becomes lines, then a card and the turns to save', () {
    talking((t) {
      expect(t.run.guests, 1);
      expect(t.talk.phase, GuestPhase.talking);
      t.said('I keep meaning to call my dad');
      t.answered('What gets in the way?');
      expect(t.talk.lines.map((l) => (l.speaker, l.text)), [
        (Speaker.user, 'I keep meaning to call my dad'),
        (Speaker.assistant, 'What gets in the way?'),
      ]);
      expect(t.run.turns, isEmpty, reason: 'not over yet');

      t.talk.finish();
      t.async.flushMicrotasks();
      expect(t.talk.phase, GuestPhase.writing);
      expect(t.mic.stops, greaterThan(0));
      expect(t.sent, contains('write_card now'));

      t.writesCard();
      t.async.flushMicrotasks();
      expect(t.talk.phase, GuestPhase.done);
      expect(t.run.card!.title, 'Calling Dad');
      expect(t.run.turns.map((r) => r.role), [Speaker.user, Speaker.assistant]);
      expect(t.speaker.stops, 1, reason: 'the microphone is given back');
    });
  });

  test('no card from Lumen: their own words stand in', () {
    talking((t) {
      t.said('I keep meaning to call my dad');
      t.talk.finish();
      t.async.elapse(const Duration(seconds: 13));
      expect(t.talk.phase, GuestPhase.done);
      expect(t.run.card!.summary, '“I keep meaning to call my dad”');
      expect(t.run.turns, hasLength(1));
    });
  });

  test('near the end Lumen is asked to close, then it ends by itself', () {
    talking((t) {
      t.said('Hello');
      t.answered('Hi.');
      t.async.elapse(const Duration(seconds: 30));
      expect(t.sent, isNot(contains('[The time is nearly up')));
      t.async.elapse(const Duration(seconds: 6));
      expect('[The time is nearly up'.allMatches(t.sent), hasLength(1));
      t.async.elapse(const Duration(seconds: 26));
      expect(t.talk.phase, GuestPhase.writing);
      t.talk.dispose();
    }, length: const Duration(minutes: 1));
  });

  test('paused, the clock stops and nothing is heard', () {
    talking((t) {
      t.talk.togglePause();
      final left = t.talk.left;
      final frames = t.socket!.audioFrames.length;
      t.mic.onChunk!(Uint8List(3200));
      t.async.elapse(const Duration(seconds: 30));
      expect(t.talk.left, left);
      expect(t.socket!.audioFrames, hasLength(frames));
      t.talk.togglePause();
      expect(t.talk.phase, GuestPhase.talking);
      t.talk.dispose();
    });
  });

  test('typed words go to Lumen and on screen', () {
    talking((t) {
      t.talk.type('  Not out loud ');
      expect(t.talk.lines.single.text, 'Not out loud');
      expect(t.sent, contains('Not out loud'));
      t.talk.dispose();
    });
  });

  test('without the microphone it is typed, and the clock still runs', () {
    fakeAsync((async) {
      final t = _Talk(async, allowed: false);
      expect(t.talk.hasMic, isFalse);
      expect(t.mic.onChunk, isNull);
      expect(t.talk.phase, GuestPhase.talking);
      t.talk.type('I miss my dad');
      async.elapse(firstConversationLength + const Duration(seconds: 30));
      expect(t.talk.phase, GuestPhase.done);
    });
  });

  test('nothing said: no card, nothing to save', () {
    talking((t) {
      t.talk.finish();
      t.async.flushMicrotasks();
      expect(t.talk.phase, GuestPhase.quiet);
      expect(t.run.card, isNull);
      expect(t.run.turns, isEmpty);
    });
  });

  test('Gemini refusing it is told apart from a dropped connection', () {
    for (final (code, phase) in [
      (1011, GuestPhase.unavailable),
      (1006, GuestPhase.failed),
      (null, GuestPhase.failed),
    ]) {
      fakeAsync((async) {
        final t = _Talk(async, answers: false);
        t.socket!.serverCloses(code, null);
        async.flushMicrotasks();
        expect(t.talk.phase, phase, reason: 'closed with $code');
        t.talk.dispose();
      });
    }
  });

  test('a phone that has had its first conversations is told apart', () {
    for (final (code, phase) in [
      ('guestLimit', GuestPhase.usedUp),
      ('providerUnavailable', GuestPhase.unavailable),
    ]) {
      fakeAsync((async) {
        final t = _Talk(async, outcome: LiveSessionRejected(code));
        expect(t.talk.phase, phase);
        t.talk.dispose();
      });
    }
  });
}
