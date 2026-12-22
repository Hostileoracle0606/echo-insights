import 'package:flutter/material.dart';

import '../../theme/lumen_colors.dart';
import '../welcome/scene_parts.dart';

/// Said as they stand, when tapped.
const firstStarters = [
  'Something from today',
  'Someone I keep thinking about',
  "I don't know where to start",
];

/// Under Lumen's greeting in the first conversation, so nobody has to think of
/// an opening.
class FirstStarters extends StatelessWidget {
  const FirstStarters({super.key, required this.onSend});

  /// Sends the sentence; returns whether it was accepted.
  final bool Function(String text) onSend;

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final text in firstStarters)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Pressable(
              onPressed: () => onSend(text),
              child: Container(
                constraints: const BoxConstraints(minHeight: 44),
                padding:
                    const EdgeInsets.symmetric(horizontal: 17, vertical: 8),
                decoration: BoxDecoration(
                  color: colors.card,
                  borderRadius: BorderRadius.circular(22),
                  border: Border.all(color: colors.border),
                ),
                child: Center(
                  widthFactor: 1,
                  heightFactor: 1,
                  child: Text(
                    text,
                    style: introText(context,
                        size: 14, color: colors.ink, weight: FontWeight.w500),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
