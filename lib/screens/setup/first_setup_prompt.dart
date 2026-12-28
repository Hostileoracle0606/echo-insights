import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../models/notebook.dart';
import '../../providers/auth_provider.dart';
import '../../providers/key_setup_provider.dart';
import '../../providers/notebooks_provider.dart';
import '../../providers/supabase_provider.dart';
import '../../services/key_setup_service.dart' show KeyStatus;
import '../dashboard/open_new_notebook.dart';
import 'prepare_for_conversation.dart';

/// Whether this launch has already decided about guiding this account, so it
/// is never guided twice.
final setupOfferedProvider =
    StateProvider.family<bool, String>((_, __) => false);

/// Guides a new account (no notebooks, no key) from the home screen: getting
/// ready, then straight into its first notebook (dashboard). A phone that needs
/// the phrase is `KeyRestorePrompt`'s; the two statuses exclude each other.
class FirstSetupPrompt extends ConsumerStatefulWidget {
  const FirstSetupPrompt({super.key});

  @override
  ConsumerState<FirstSetupPrompt> createState() => _FirstSetupPromptState();
}

class _FirstSetupPromptState extends ConsumerState<FirstSetupPrompt> {
  Future<void> _offer(
    String account, {
    required bool hasNotebooks,
    required bool needsSetup,
  }) async {
    if (!mounted || ref.read(setupOfferedProvider(account))) return;
    if (!hasNotebooks && !needsSetup) return;
    // Claimed before anything shows. An account with notebooks is claimed too:
    // it is not new, even once it has deleted them all.
    ref.read(setupOfferedProvider(account).notifier).state = true;
    if (hasNotebooks) return;

    // Given up once this screen has gone, or New notebook was tapped while no
    // step was covering it: that one gets ready by itself.
    bool wanted() => mounted && !ref.read(creatingNotebookProvider);
    final ready =
        await prepareForConversation(context, ref, stillWanted: wanted);
    if (!ready || !mounted) return;

    // Getting ready takes a while: look again before making one.
    List<Notebook>? now;
    try {
      now = await ref.read(supabaseServiceProvider).listNotebooks();
    } catch (_) {
      // Said below, once it is known whose screen this is.
    }
    // This screen outlasts an account change until the next frame, and a
    // notebook made now would be the new account's.
    if (!mounted || ref.read(authProvider).valueOrNull?.id != account) return;
    if (now == null) {
      // Nothing to say if New notebook was tapped meanwhile: that one speaks
      // for itself.
      if (!ref.read(creatingNotebookProvider)) showCantCreateNotebook(context);
      return;
    }
    if (now.isNotEmpty) {
      // Home is still saying there are none.
      ref.invalidate(notebooksProvider);
      return;
    }
    // One asked for meanwhile is refused by [openNewNotebook] itself.
    await openNewNotebook(context, ref, prepared: true);
  }

  @override
  Widget build(BuildContext context) {
    final account = ref.watch(authProvider.select((u) => u.valueOrNull?.id));
    final notebooks = ref.watch(notebooksProvider);
    final status = ref.watch(keyStatusProvider);
    // Both answers in, and neither a failure.
    if (account != null &&
        !notebooks.isLoading &&
        !notebooks.hasError &&
        !status.isLoading &&
        !status.hasError) {
      final hasNotebooks = notebooks.requireValue.isNotEmpty;
      final needsSetup = status.requireValue == KeyStatus.needsSetup;
      // Nothing can be claimed or shown while this is being built.
      WidgetsBinding.instance.addPostFrameCallback((_) => _offer(
            account,
            hasNotebooks: hasNotebooks,
            needsSetup: needsSetup,
          ));
    }
    return const SizedBox.shrink();
  }
}
