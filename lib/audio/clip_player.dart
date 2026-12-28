import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Plays one bundled clip (ios/Runner/AppDelegate.swift, `ClipPlayer`) and
/// gives the audio session back afterwards. A clip is never worth an error:
/// every failure is swallowed.
class ClipPlayer {
  ClipPlayer([MethodChannel? channel])
      : _channel = channel ?? const MethodChannel('lumen/clip');

  final MethodChannel _channel;

  /// Starts [asset], [at] seconds in. True once it is playing, false if it
  /// will not play. A short clip respects the silent switch; [narration] was
  /// asked for, so it plays through it, as a video does.
  Future<bool> play(String asset,
      {double at = 0, bool narration = false}) async {
    try {
      return await _channel.invokeMethod<bool>('play', {
            'asset': asset,
            if (at > 0) 'at': at,
            if (narration) 'narration': true,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Seconds in, or null when nothing can be heard: not playing, or the
  /// volume is all the way down.
  Future<double?> position() async {
    try {
      return await _channel.invokeMethod<double>('position');
    } catch (_) {
      return null;
    }
  }

  Future<void> stop() async {
    try {
      await _channel.invokeMethod<void>('stop');
    } catch (_) {}
  }
}

final clipPlayerProvider = Provider<ClipPlayer>((_) => ClipPlayer());
