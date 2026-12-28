import 'package:flutter/material.dart';

/// An iPhone reports Reduce Motion as `reduceMotion`, which [MediaQuery] does
/// not carry. Below this, `disableAnimations` is true for it too.
class ReducedMotion extends StatefulWidget {
  const ReducedMotion({super.key, required this.child});

  final Widget child;

  @override
  State<ReducedMotion> createState() => _ReducedMotionState();
}

class _ReducedMotionState extends State<ReducedMotion>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  // MediaQuery does not change with this flag, so nothing else would rebuild.
  @override
  void didChangeAccessibilityFeatures() => setState(() {});

  @override
  Widget build(BuildContext context) {
    final data = MediaQuery.of(context);
    final features = View.of(context).platformDispatcher.accessibilityFeatures;
    return MediaQuery(
      data: data.copyWith(
          disableAnimations: data.disableAnimations || features.reduceMotion),
      child: widget.child,
    );
  }
}
