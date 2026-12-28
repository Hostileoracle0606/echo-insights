import 'package:flutter/material.dart';

import '../../theme/lumen_colors.dart';
import '../../widgets/lumen_ui.dart';

/// Shown when Lumen couldn't join a new notebook in time.
class LumenJoinFailedBanner extends StatelessWidget {
  const LumenJoinFailedBanner({
    super.key,
    this.unavailable = false,
    required this.onRetry,
    required this.onOpenWithoutVoice,
  });

  /// The fault is on Lumen's side: nobody is sent to check their connection.
  final bool unavailable;
  final VoidCallback onRetry;
  final VoidCallback onOpenWithoutVoice;

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    return LumenCard(
      padding: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(22, 20, 12, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              "Lumen couldn't join",
              style: lumenTitle(context, size: 24),
            ),
            const SizedBox(height: 8),
            Text(
              unavailable
                  ? "Something is wrong on Lumen's side. It isn't your "
                      'connection. Please try again in a little while, or '
                      'open the notebook and start talking later.'
                  : 'Check your connection and try again, or open the '
                      'notebook and start talking later.',
              style: lumenText(context),
            ),
            // Wraps the buttons onto two lines when a narrow phone (or a
            // large text size) can't fit them side by side.
            OverflowBar(
              alignment: MainAxisAlignment.end,
              overflowAlignment: OverflowBarAlignment.end,
              children: [
                TextButton(
                  onPressed: onOpenWithoutVoice,
                  child: const Text('Open without voice'),
                ),
                TextButton(
                  onPressed: onRetry,
                  style: TextButton.styleFrom(foregroundColor: colors.youLabel),
                  child: const Text('Retry'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
