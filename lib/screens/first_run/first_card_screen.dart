import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../first_run/billing.dart';
import '../../first_run/first_run.dart';
import '../../theme/lumen_colors.dart';
import '../../widgets/lumen_ui.dart';
import 'leave_first_conversation.dart';

/// What they leave the first conversation with, before anything is asked.
class FirstCardScreen extends ConsumerWidget {
  const FirstCardScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colors = context.lumenColors;
    final run = ref.watch(firstRunProvider);
    final card = run.card;
    if (card == null) return const Scaffold();
    Widget label(String text, Color color) => Padding(
          padding: const EdgeInsets.only(top: 20, bottom: 5),
          child: Text(text,
              style: lumenText(context,
                  size: 13,
                  height: 20 / 13,
                  weight: FontWeight.w600,
                  color: color)),
        );
    return Scaffold(
      body: LumenPage(
        safeTop: MediaQuery.paddingOf(context).top,
        top: const [],
        middle: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Semantics(
                header: true,
                child:
                    Text("Here's what stood out.", style: lumenTitle(context)),
              ),
              const SizedBox(height: 28),
              LumenCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    FirstCardHead(title: card.title),
                    label('What you talked about', colors.lumenLabel),
                    Text(card.summary,
                        style: lumenText(context, size: 17, color: colors.ink)),
                    if (card.question.isNotEmpty) ...[
                      const SizedBox(height: 22),
                      const Divider(height: 1),
                      label('What Lumen might ask next time', colors.youLabel),
                      Text(card.question,
                          style: lumenSerif(context,
                              size: 23, height: 1.25, color: colors.lumenBody)),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
        bottom: [
          LumenButton(
            key: const Key('keepGoing'),
            label: 'Keep this going',
            onPressed: () async {
              final offered =
                  !run.paid && await ref.read(billingOfferedProvider.future);
              if (context.mounted) {
                context.push(offered ? '/first/plans' : '/first/save');
              }
            },
          ),
          const SizedBox(height: 6),
          LumenLink(
            key: const Key('cardNotNow'),
            label: 'Not now',
            onPressed: () =>
                leaveFirstConversation(context, ref, stay: 'Go back'),
          ),
        ],
      ),
    );
  }
}

/// "Today" and the title with its light.
class FirstCardHead extends StatelessWidget {
  const FirstCardHead({super.key, required this.title});
  final String title;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Today',
              style: lumenText(context,
                  size: 13, height: 20 / 13, weight: FontWeight.w500)),
          const SizedBox(height: 4),
          DottedTitle(title),
        ],
      );
}
