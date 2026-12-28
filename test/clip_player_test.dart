import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/audio/clip_player.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('lumen/clip');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('play sends the asset and returns the native answer', () async {
    final calls = <MethodCall>[];
    Object? answer = true;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return answer;
    });

    expect(await ClipPlayer().play('assets/audio/a.wav'), isTrue);
    expect(calls.single.method, 'play');
    expect(calls.single.arguments, {'asset': 'assets/audio/a.wav'});

    answer = false;
    expect(await ClipPlayer().play('assets/audio/a.wav'), isFalse);
    answer = null;
    expect(await ClipPlayer().play('assets/audio/a.wav'), isFalse);
  });

  test('the narration starts where the film is, and says how far it is',
      () async {
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return call.method == 'play' ? true : 12.5;
    });
    await ClipPlayer().play('a.m4a', at: 12, narration: true);
    expect(calls.single.arguments,
        {'asset': 'a.m4a', 'at': 12.0, 'narration': true});
    expect(await ClipPlayer().position(), 12.5);
  });

  test('stop calls the native side', () async {
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return null;
    });
    await ClipPlayer().stop();
    expect(calls, ['stop']);
  });

  test('a missing or failing native side is swallowed', () async {
    expect(await ClipPlayer().play('a.wav'), isFalse);
    await ClipPlayer().stop();

    messenger.setMockMethodCallHandler(
        channel, (_) async => throw PlatformException(code: 'clip'));
    expect(await ClipPlayer().play('a.wav'), isFalse);
    await ClipPlayer().stop();
  });
}
