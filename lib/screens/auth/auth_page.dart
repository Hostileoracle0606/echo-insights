import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../../theme/lumen_colors.dart';
import '../../widgets/lumen_ui.dart';

/// Signing in, signing up and what belongs to them: a way back, a title at
/// the top and the form at the bottom.
class AuthPage extends StatelessWidget {
  const AuthPage({
    super.key,
    required this.title,
    required this.children,
    this.titleSize = 50,
    this.intro,
    this.notice,
    this.changed = false,
    this.back = true,
  });

  final String title;
  final double titleSize;
  final String? intro;

  /// What just happened, said under the title.
  final String? notice;

  /// The title now says something new, for VoiceOver.
  final bool changed;
  final bool back;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Scaffold(
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: EdgeInsets.only(
                  left: 10, top: MediaQuery.paddingOf(context).top),
              child: Align(
                alignment: Alignment.centerLeft,
                child: back
                    ? LumenBack(
                        key: const Key('authBack'),
                        onPressed: () => context.canPop()
                            ? context.pop()
                            : context.go('/welcome'),
                      )
                    : const SizedBox(height: 44),
              ),
            ),
            Expanded(
              child: LumenPage(
                safeTop: 0,
                topPadding: 4,
                top: [
                  Semantics(
                    header: true,
                    liveRegion: changed,
                    child: Text(title,
                        style: lumenTitle(context, size: titleSize)),
                  ),
                  if (intro != null) ...[
                    const SizedBox(height: 12),
                    Text(intro!, style: lumenText(context, size: 17)),
                  ],
                  if (notice != null) ...[
                    const SizedBox(height: 12),
                    Text(
                      notice!,
                      key: const Key('loginNotice'),
                      style: lumenText(context, color: context.lumenColors.ink),
                    ),
                  ],
                  const SizedBox(height: 24),
                ],
                bottom: children,
              ),
            ),
          ],
        ),
      );
}

/// Why it did not work, under the fields.
class AuthErrorText extends StatelessWidget {
  const AuthErrorText(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 12),
        child: Semantics(
          liveRegion: true,
          child: Text(
            text,
            style: lumenText(context,
                size: 14, color: Theme.of(context).colorScheme.error),
          ),
        ),
      );
}
