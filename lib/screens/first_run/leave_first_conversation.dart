import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:share_plus/share_plus.dart';

import '../../first_run/first_run.dart';
import '../../widgets/lumen_ui.dart';

/// "Not now" after a first conversation: asks once, then lets it go.
/// [stay] is what the way back is called.
Future<void> leaveFirstConversation(
  BuildContext context,
  WidgetRef ref, {
  required String stay,
}) async {
  final run = ref.read(firstRunProvider);
  final leave = await showLumenSheet<bool>(
    context,
    builder: (_) => _NotNow(card: run.card, stay: stay),
  );
  if (leave != true || !context.mounted) return;
  run.clear();
  context.go('/welcome');
}

class _NotNow extends StatelessWidget {
  const _NotNow({required this.card, required this.stay});
  final FirstCard? card;
  final String stay;

  @override
  Widget build(BuildContext context) {
    final card = this.card;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text("That's all right.", style: lumenTitle(context, size: 32)),
        const SizedBox(height: 12),
        Text(
          card == null
              ? "I'll be here whenever you like."
              : "Your card is yours to keep either way. The conversation "
                  "itself won't be saved.",
          style: lumenText(context),
        ),
        const SizedBox(height: 26),
        if (card != null) ...[
          LumenButton(
            key: const Key('keepCard'),
            label: 'Keep my card',
            onPressed: () => SharePlus.instance.share(ShareParams(
              text: [card.title, card.summary, card.question]
                  .where((t) => t.isNotEmpty)
                  .join('\n\n'),
            )),
          ),
          const SizedBox(height: 10),
        ],
        LumenButton(
          label: stay,
          kind: LumenButtonKind.light,
          onPressed: () => Navigator.of(context).pop(false),
        ),
        const SizedBox(height: 6),
        LumenLink(
          key: const Key('finishHere'),
          label: 'Finish here',
          onPressed: () => Navigator.of(context).pop(true),
        ),
      ],
    );
  }
}
