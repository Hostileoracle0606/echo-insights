import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../../theme/lumen_colors.dart';
import '../../theme/lumen_text.dart';
import '../welcome/light.dart';
import '../welcome/scene_parts.dart';
import 'social_sign_in.dart';

/// Where the introduction ends (`/auth/start`): make an account, or sign in
/// to one. The light comes to rest as the title's full stop.
class StartScreen extends StatefulWidget {
  const StartScreen({super.key, this.story});

  /// The story picked in the introduction, for Back; null when it was not
  /// what led here.
  final int? story;

  @override
  State<StartScreen> createState() => _StartScreenState();
}

class _StartScreenState extends State<StartScreen>
    with SingleTickerProviderStateMixin {
  late final AnimationController _enter =
      AnimationController(vsync: this, duration: SceneEntrance.duration);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _enter.value = 1;
    } else if (_enter.isDismissed) {
      _enter.forward();
    }
  }

  @override
  void dispose() {
    _enter.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bar = introBarBottom(context);
    return Scaffold(
      body: LightStage(
        scene: 0,
        // Scrolled, the light goes out of sight with the title it ends.
        clipTop: bar,
        child: Stack(
          fit: StackFit.expand,
          children: [
            SceneEntrance(entrance: _enter, child: _page(context)),
            Positioned(
              left: 14,
              top: bar - 44,
              child: IntroBack(
                key: const Key('startBack'),
                onPressed: () =>
                    context.go('/welcome', extra: widget.story ?? 0),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _page(BuildContext context) {
    final colors = context.lumenColors;
    final short = isShortPhone(context);
    return ScenePage(
      top: const [],
      bottom: [
        const Rise(child: _Title()),
        Rise(
          order: 1,
          child: Padding(
            padding: const EdgeInsets.only(top: 16, bottom: 34),
            child: Text(
              'Nothing from the introduction was saved.',
              style: introText(context, size: short ? 14 : 16),
            ),
          ),
        ),
        const Rise(
          order: 2,
          child: SocialSignInButtons(
            signup: true,
            divider: false,
            appleLabel: 'Continue with Apple',
          ),
        ),
        const SizedBox(height: 10),
        Rise(
          order: 4,
          child: Pressable(
            key: const Key('startUseEmail'),
            onPressed: () => context.go('/auth/signup'),
            child: Container(
              constraints: const BoxConstraints(minHeight: 56),
              margin: const EdgeInsets.only(bottom: 10),
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: colors.card,
                border: Border.all(color: colors.border),
                borderRadius: BorderRadius.circular(28),
              ),
              child: Text(
                'Use my email',
                textAlign: TextAlign.center,
                style: introText(context,
                    color: colors.ink, weight: FontWeight.w500),
              ),
            ),
          ),
        ),
        Rise(
          order: 5,
          child: IntroTextButton(
            key: const Key('startHaveAccount'),
            label: 'I already have an account',
            onPressed: () => context.go('/auth/login'),
          ),
        ),
      ],
    );
  }
}

/// "Your turn", with the light for its full stop.
class _Title extends StatelessWidget {
  const _Title();

  @override
  Widget build(BuildContext context) {
    final size = isShortPhone(context) ? 48.0 : 58.0;
    // The light grows with the words around it.
    final light = MediaQuery.textScalerOf(context).scale(size) / size * 14;
    return Semantics(
      key: const Key('startTitle'),
      header: true,
      label: 'Your turn.',
      excludeSemantics: true,
      child: Text.rich(
        TextSpan(
          text: 'Your turn',
          children: [
            WidgetSpan(
              // Its bottom rests on the baseline, as a full stop does.
              alignment: PlaceholderAlignment.aboveBaseline,
              baseline: TextBaseline.alphabetic,
              child: Padding(
                padding: const EdgeInsets.only(left: 3),
                // The span scales this box with the text; the light is
                // painted by the stage, so it is told its size.
                child: SizedBox.square(
                  dimension: 14,
                  child: OverflowBox(
                    maxWidth: light,
                    maxHeight: light,
                    child: LightAnchor(scene: 0, size: light, pulsing: true),
                  ),
                ),
              ),
            ),
          ],
        ),
        style: LumenText.display(
          size: size,
          height: .98,
          color: context.lumenColors.ink,
        ).copyWith(
          letterSpacing: -1.9,
          leadingDistribution: TextLeadingDistribution.even,
        ),
      ),
    );
  }
}
