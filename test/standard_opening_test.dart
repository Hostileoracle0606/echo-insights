// Lumen's greeting is a bundled clip played locally on every session start,
// so Gemini never has to generate (and bill) an opening.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/audio/standard_opening.dart';
import 'package:lumen/logic/conversation_policy.dart';
import 'package:lumen/models/session_brief.dart';

Uint8List wav({int rate = 24000, int channels = 1, int bits = 16, int samples = 4}) {
  final pcm = Uint8List(samples * channels * bits ~/ 8);
  final b = ByteData(44);
  void ascii(int at, String s) {
    for (var i = 0; i < s.length; i++) {
      b.setUint8(at + i, s.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  b.setUint32(4, 36 + pcm.length, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  b.setUint32(16, 16, Endian.little);
  b.setUint16(20, 1, Endian.little);
  b.setUint16(22, channels, Endian.little);
  b.setUint32(24, rate, Endian.little);
  b.setUint32(28, rate * channels * bits ~/ 8, Endian.little);
  b.setUint16(32, channels * bits ~/ 8, Endian.little);
  b.setUint16(34, bits, Endian.little);
  ascii(36, 'data');
  b.setUint32(40, pcm.length, Endian.little);
  return Uint8List.fromList([...b.buffer.asUint8List(), ...pcm]);
}

void main() {
  test('parses PCM16 mono WAV into samples and rate', () {
    final clip = parsePcm16Wav(wav(rate: 24000, samples: 10));
    expect(clip.sampleRate, 24000);
    expect(clip.pcm.length, 20);
  });

  test('rejects audio the player cannot play as-is', () {
    expect(() => parsePcm16Wav(wav(channels: 2)), throwsFormatException);
    expect(() => parsePcm16Wav(wav(bits: 8)), throwsFormatException);
    expect(() => parsePcm16Wav(Uint8List(10)), throwsFormatException);
  });

  test('splits the clip into short chunks for smooth streaming', () {
    final clip = StandardOpening(
      text: 'Hi',
      pcm: Uint8List(24000 * 2), // 1s at 24kHz
      sampleRate: 24000,
    );
    final chunks = clip.chunks(const Duration(milliseconds: 250)).toList();
    expect(chunks, hasLength(4));
    expect(chunks.fold<int>(0, (n, c) => n + c.length), 48000);
    expect(clip.duration, const Duration(seconds: 1));
  });

  test('the bundled greeting is a short 24kHz clip with matching words', () {
    final text = File('assets/audio/lumen_opening.txt').readAsStringSync().trim();
    final parsed =
        parsePcm16Wav(File('assets/audio/lumen_opening.wav').readAsBytesSync());
    final clip = StandardOpening(
      text: text,
      pcm: parsed.pcm,
      sampleRate: parsed.sampleRate,
    );
    expect(text, isNotEmpty);
    expect(clip.sampleRate, 24000);
    // Long enough to be real speech, short enough not to hold the floor.
    expect(clip.duration, greaterThan(const Duration(seconds: 1)));
    expect(clip.duration, lessThan(const Duration(seconds: 6)));
  });

  test('the prompt points at [opening said], never a hard-coded greeting', () {
    // Which clip played varies (intro, brief, fallback); the exact words go
    // in the up-front context, so the prompt must not name one of them.
    final intro =
        File('assets/audio/lumen_opening.txt').readAsStringSync().trim();
    final returning =
        File('assets/audio/lumen_returning.txt').readAsStringSync().trim();
    expect(geminiLiveSystemInstruction, contains('[opening said]'));
    expect(geminiLiveSystemInstruction, contains('[session brief]'));
    expect(geminiLiveSystemInstruction, isNot(contains(intro)));
    expect(geminiLiveSystemInstruction, isNot(contains(returning)));
  });

  test('the prompt says "someone" may stand in for a forgotten person, naming nobody',
      () {
    // BUG-2. Same wording as the Lambda prompts (infra/test/forgotten-note).
    expect(
        geminiLiveSystemInstruction,
        contains('"someone" may stand in for a person the user asked you to '
            "forget. Don't ask who it is, guess, or bring them up."));
  });

  test('the prompt explains alreadyRaised both ways and an empty thread', () {
    final opening = geminiLiveSystemInstruction
        .split('SESSION OPENING:')
        .last
        .split('SILENCE:')
        .first;
    expect(opening, contains('`alreadyRaised: false`: the greeting asked about '
        '`openingThread`'));
    expect(opening, contains("don't ask it again"));
    expect(opening, contains('`alreadyRaised: true`: the greeting did NOT ask '
        'about it'));
    expect(opening, contains('background only'));
    expect(opening, contains("don't steer back to it"));
    expect(opening, contains('If `openingThread` is empty, the greeting asked '
        'nothing specific'));
    expect(opening, isNot(contains('its `openingThread` is what the greeting '
        'asked about')), reason: 'no longer unconditional');
  });

  test('what Lumen knows is not raised before they bring it up', () {
    final opening = geminiLiveSystemInstruction
        .split('SESSION OPENING:')
        .last
        .split('SILENCE:')
        .first;
    expect(opening, contains("don't mention anything from `focus`"));
    expect(opening, contains('that thread is finished'));
    expect(opening, contains('[time away]'));
  });

  test('how long it has been, in plain words', () {
    expect(timeAway(null), isNull);
    expect(timeAway(const Duration(seconds: 50)), isNull);
    expect(timeAway(const Duration(minutes: -5)), isNull);
    expect(timeAway(const Duration(minutes: 3)), 'only a few minutes');
    expect(timeAway(const Duration(minutes: 60)), 'about an hour');
    expect(timeAway(const Duration(hours: 5)), 'about 5 hours');
    expect(timeAway(const Duration(hours: 26)), 'about a day');
    expect(timeAway(const Duration(days: 3)), 'about 3 days');
    expect(timeAway(const Duration(days: 21)), 'about 3 weeks');
    expect(timeAway(const Duration(days: 90)), 'about 3 months');
    expect(
      openingContext(
        openingLine: 'Hey, good to see you.',
        briefAlreadyRaised: false,
        graphSummary: const {'entityCount': 0},
        sinceLastTalk: const Duration(days: 3),
      ),
      '[opening said] "Hey, good to see you."\n'
      '[time away] It has been about 3 days since you last talked.\n'
      '[graph summary] {"entityCount":0}',
    );
  });

  test('the opening context: what was said, the brief, then the graph', () {
    final brief = SessionBrief(
      focus: const ['Maya'],
      openingThread: 'the new job',
      openingLine: 'Hey! How is the new job?',
      createdAt: DateTime.utc(2026, 10, 27),
      playedAt: null,
      pcm: Uint8List(2),
      sampleRate: 24000,
    );
    expect(
      openingContext(
        openingLine: 'Hey! How is the new job?',
        brief: brief,
        briefAlreadyRaised: false,
        graphSummary: const {'entityCount': 0},
      ),
      '[opening said] "Hey! How is the new job?"\n'
      '[session brief] {"focus":["Maya"],"openingThread":"the new job",'
      '"alreadyRaised":false}\n'
      '[graph summary] {"entityCount":0}',
    );
    expect(
      openingContext(
        openingLine: null,
        brief: null,
        briefAlreadyRaised: true,
        graphSummary: const {'entityCount': 0},
      ),
      '[graph summary] {"entityCount":0}',
    );
  });

  test('the returning-user greeting is a bundled 24kHz clip that skips the intro', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final clip = await StandardOpening.loadReturning(rootBundle);
    final text = File('assets/audio/lumen_returning.txt').readAsStringSync().trim();
    expect(clip.sampleRate, 24000);
    expect(clip.pcm, isNotEmpty);
    expect(clip.text, text);
    expect(clip.text, isNot(contains("I'm Lumen")));
  });

  test('the returning-user greeting is a bundled 24kHz clip that skips the intro', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final clip = await StandardOpening.loadReturning(rootBundle);
    final text = File('assets/audio/lumen_returning.txt').readAsStringSync().trim();
    expect(clip.sampleRate, 24000);
    expect(clip.pcm, isNotEmpty);
    expect(clip.text, text);
    expect(clip.text, isNot(contains("I'm Lumen")));
  });
}
