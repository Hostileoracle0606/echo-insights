import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../first_run/first_run.dart';
import '../../theme/lumen_colors.dart';
import '../../widgets/lumen_ui.dart';
import '../auth/social_sign_in.dart';
import 'first_card_screen.dart';

/// Making an account, now that there is something to put in it.
class SaveScreen extends ConsumerWidget {
  const SaveScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colors = context.lumenColors;
    final run = ref.watch(firstRunProvider);
    final card = run.card;
    final kept =
        card == null ? 'everything we talk about' : 'this conversation';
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
              if (card != null) ...[
                LumenCard(
                  padding: const EdgeInsets.fromLTRB(22, 20, 22, 22),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      FirstCardHead(title: card.title),
                      const SizedBox(height: 10),
                      Row(children: [
                        Container(
                          width: 7,
                          height: 7,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            border: Border.all(color: colors.amber, width: 1.5),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text('Waiting to be saved',
                            style:
                                lumenText(context, size: 14, height: 20 / 14)),
                      ]),
                    ],
                  ),
                ),
                const SizedBox(height: 38),
              ],
              Semantics(
                header: true,
                child: Text('Make it yours.',
                    style: lumenTitle(context, size: 50)),
              ),
              const SizedBox(height: 12),
              Text(
                run.paid
                    ? 'Thank you, your plan is ready. An account keeps it, '
                        'and $kept, with you.'
                    : 'An account keeps $kept with you.',
                style: lumenText(context),
              ),
            ],
          ),
        ),
        bottom: [
          const SocialSignInButtons(
              signup: true, appleLabel: 'Continue with Apple', divider: false),
          const SizedBox(height: 10),
          LumenButton(
            key: const Key('useEmail'),
            label: 'Use my email',
            kind: LumenButtonKind.light,
            onPressed: () => context.push('/auth/signup'),
          ),
          const SizedBox(height: 6),
          LumenLink(
            key: const Key('haveAccount'),
            label: 'I already have an account',
            onPressed: () => context.push('/auth/login'),
          ),
        ],
      ),
    );
  }
}
