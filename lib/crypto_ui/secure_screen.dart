import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Dart side of the native screen-capture guard
/// (ios/Runner/ScreenCaptureGuard.swift, channel `lumen/secure_screen`).
///
/// While on: the window is drawn through a secure text field's layer, which
/// iOS leaves out of screenshots and recordings, and an opaque cover goes up
/// whenever the screen is being recorded or mirrored. UNVERIFIED on a real
/// device (LM-91 results doc). Without the native side (tests, other
/// platforms) calls do nothing.
class SecureScreenChannel {
  SecureScreenChannel([MethodChannel? channel])
      : _channel = channel ?? const MethodChannel('lumen/secure_screen');

  final MethodChannel _channel;

  Future<void> setSecure(bool on) async {
    try {
      await _channel.invokeMethod<void>('setSecure', on);
    } catch (_) {
      // No native side. Nothing to add; never log.
    }
  }
}

/// Keeps the screen guard on while [child] is in the tree. Counted, so two
/// secure screens stacked do not switch it off when the top one closes.
class SecureScreen extends StatefulWidget {
  const SecureScreen({super.key, required this.child, this.channel});

  final Widget child;
  final SecureScreenChannel? channel;

  @override
  State<SecureScreen> createState() => _SecureScreenState();
}

class _SecureScreenState extends State<SecureScreen> {
  static int _active = 0;
  late final SecureScreenChannel _channel =
      widget.channel ?? SecureScreenChannel();

  @override
  void initState() {
    super.initState();
    if (_active++ == 0) _channel.setSecure(true);
  }

  @override
  void dispose() {
    if (--_active == 0) _channel.setSecure(false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
