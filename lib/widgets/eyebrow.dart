import 'package:flutter/material.dart';

import '../theme/lumen_colors.dart';
import '../theme/lumen_text.dart';

/// The small label above a section ("This week · 3 wins").
class Eyebrow extends StatelessWidget {
  final String text;

  /// Defaults to mutedForeground. Use youLabel/lumenLabel for "You"/"Lumen"
  /// labels; never sage or amber (too faint for small text).
  final Color? color;

  const Eyebrow(this.text, {super.key, this.color});

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: LumenText.eyebrow(color ?? context.lumenColors.mutedForeground),
    );
  }
}
