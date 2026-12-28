import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers/auth_provider.dart';
import '../providers/key_manager_provider.dart';
import '../providers/key_setup_provider.dart';
import '../providers/words_pending_provider.dart';
import '../theme/lumen_colors.dart';
import '../widgets/lumen_ui.dart';
import 'recovery_copy.dart';
import 'recovery_setup_controller.dart';
import 'recovery_setup_screen.dart';
import 'recovery_show_controller.dart';
import 'recovery_show_screen.dart';

/// Shows this account's twelve words: with the check that they were copied
/// right while that is still owed, and on their own after that. Offered only
/// where [sealedAccountProvider] is true, so this phone has the key.
Future<void> openRecoveryWords(BuildContext context, WidgetRef ref) async {
  final user = ref.read(authProvider).valueOrNull;
  if (user == null) return;
  final keys = ref.read(keyManagerProvider);
  final pending = ref.read(wordsPendingProvider.notifier);
  final reauth = appReauth(context);
  if (ref.read(wordsPendingProvider).valueOrNull ?? false) {
    final controller = RecoverySetupController(
      keyManager: keys,
      reauth: reauth,
      onComplete: () => pending.written(user.id),
    );
    await Navigator.of(context, rootNavigator: true).push(MaterialPageRoute(
      fullscreenDialog: true,
      builder: (_) => RecoverySetupScreen(controller: controller),
    ));
    controller.dispose();
  } else {
    final controller = RecoveryShowController(keyManager: keys, reauth: reauth);
    await Navigator.of(context, rootNavigator: true).push(MaterialPageRoute(
      builder: (_) => RecoveryShowScreen(controller: controller),
    ));
    controller.dispose();
  }
}

/// Asks for the twelve words to be written down, until they are. Nothing
/// otherwise.
class WordsReminder extends ConsumerWidget {
  const WordsReminder({super.key, this.padding = EdgeInsets.zero});

  final EdgeInsets padding;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final owed = (ref.watch(wordsPendingProvider).valueOrNull ?? false) &&
        ref.watch(sealedAccountProvider);
    if (!owed) return const SizedBox.shrink();
    final colors = context.lumenColors;
    return Padding(
      padding: padding,
      child: LumenCard(
        key: const Key('wordsReminder'),
        padding: const EdgeInsets.fromLTRB(20, 16, 14, 16),
        onTap: () => openRecoveryWords(context, ref),
        child: Row(children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  RecoveryCopy.reminderTitle,
                  style: lumenText(context,
                      size: 17,
                      height: 23 / 17,
                      weight: FontWeight.w600,
                      color: colors.ink),
                ),
                const SizedBox(height: 3),
                Text(RecoveryCopy.reminderBody,
                    style: lumenText(context, size: 14, height: 1.45)),
              ],
            ),
          ),
          const SizedBox(width: 10),
          Icon(Icons.chevron_right_rounded, color: colors.mutedForeground),
        ]),
      ),
    );
  }
}
