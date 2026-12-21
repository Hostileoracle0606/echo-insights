import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Plays one short bundled clip (ios/Runner/AppDelegate.swift, `ClipPlayer`).
/// It respects the silent switch and gives the audio session back afterwards.
/// A clip is never worth an error: every failure is swallowed.
class ClipPlayer {
  ClipPlayer([MethodChannel? channel])
      : _channel = channel ?? const MethodChannel('lumen/clip');

  final MethodChannel _channel;

  /// Starts [asset] from the beginning. True once it is playing, false if it
  /// will not play.
  Future<bool> play(String asset) async {
    try {
      return await _channel.invokeMethod<bool>('play', {'asset': asset}) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<void> stop() async {
    try {
      await _channel.invokeMethod<void>('stop');
    } catch (_) {}
  }
}

final clipPlayerProvider = Provider<ClipPlayer>((_) => ClipPlayer());
