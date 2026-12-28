import 'package:flutter/material.dart';

import '../../theme/lumen_colors.dart';
import '../../widgets/lumen_ui.dart';

/// "How we protect your words." DRAFT wording: the owner has not approved it,
/// so a release build shows Who hears you instead (see `welcome_screen.dart`
/// and `ownerApprovedPrivacyCopy`).
class KeptPrivateScreen extends StatelessWidget {
  const KeptPrivateScreen({super.key});

  static const _controls = [
    ('Off the record', "While it's on, nothing is saved."),
    ('Forget', 'Lumen lets go of a person.'),
    ('App lock', 'Ask for Face ID or a passcode.'),
    ('Auto-delete', 'Clear old transcripts for you.'),
    ('Sent log', 'See the text Lumen sent, for 7 days.'),
  ];

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    final body = lumenText(context, size: 15, height: 1.45);
    Text heading(String text, Color color) => Text(
          text,
          style: lumenText(context,
              size: 17, height: 24 / 17, weight: FontWeight.w600, color: color),
        );
    Widget sample(String who, String name, Color mark) => Row(
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            SizedBox(
                width: 76,
                child: Text(who,
                    style: lumenText(context, size: 14, height: 20 / 14))),
            Expanded(
              child: Text.rich(
                TextSpan(children: [
                  TextSpan(text: name, style: TextStyle(backgroundColor: mark)),
                  const TextSpan(text: ' is moving in May.'),
                ]),
                style: lumenSerif(context,
                    size: 19, height: 28 / 19, color: colors.ink),
              ),
            ),
          ],
        );
    return Scaffold(
      body: Stack(
        children: [
          LumenPage(
            top: [
              Semantics(
                header: true,
                child: Text('How we protect\nyour words.',
                    style: lumenTitle(context)),
              ),
              Container(
                margin: const EdgeInsets.only(top: 16),
                padding: const EdgeInsets.fromLTRB(20, 14, 20, 16),
                decoration: BoxDecoration(
                  color: colors.ink,
                  borderRadius: BorderRadius.circular(24),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(children: [
                      Expanded(
                          child: heading('Locked on your phone', colors.paper)),
                      Icon(Icons.lock_outline_rounded,
                          size: 20, color: colors.amber),
                    ]),
                    const SizedBox(height: 8),
                    Text(
                      'Saved transcripts, journal entries, closing cards and '
                      'briefs are locked, and the key stays with you. Our '
                      'server only holds a copy locked with your recovery '
                      'phrase.',
                      style: body.copyWith(color: colors.border),
                    ),
                  ],
                ),
              ),
              Container(
                margin: const EdgeInsets.only(top: 10),
                padding: const EdgeInsets.fromLTRB(20, 14, 20, 16),
                decoration: BoxDecoration(
                  color: colors.card,
                  border: Border.all(color: colors.border),
                  borderRadius: BorderRadius.circular(24),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    heading('Real names swapped out', colors.ink),
                    const SizedBox(height: 8),
                    sample('You say', 'Maya', colors.amberSoft),
                    sample('We send', 'Nora', colors.secondary),
                    const SizedBox(height: 8),
                    Text(
                      'Before Amazon and Google turn your words into notes '
                      'and cards, your phone swaps the names it knows for '
                      'made-up ones.',
                      style: body,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 20),
              for (final (name, what) in _controls)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: 112,
                        child: Text(name,
                            style: lumenText(context,
                                size: 15,
                                height: 1.45,
                                weight: FontWeight.w600,
                                color: colors.ink)),
                      ),
                      Expanded(child: Text(what, style: body)),
                    ],
                  ),
                ),
              const SizedBox(height: 12),
            ],
            bottom: [
              LumenButton(
                key: const Key('keptPrivateDone'),
                label: 'Got it',
                onPressed: () => Navigator.of(context).pop(),
              ),
            ],
          ),
          Positioned(
            right: 14,
            top: lumenBarBottom(context) - 44,
            child: IconButton(
              tooltip: 'Close',
              icon: Icon(Icons.close, color: colors.mutedForeground),
              onPressed: () => Navigator.of(context).pop(),
            ),
          ),
        ],
      ),
    );
  }
}
