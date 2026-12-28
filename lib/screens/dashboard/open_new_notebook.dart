import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../models/notebook.dart';
import '../../providers/supabase_provider.dart';
import '../setup/prepare_for_conversation.dart';

/// True from the moment a new notebook is asked for until that fails, or the
/// home screen has been left for it. Only one is ever being made.
final creatingNotebookProvider = StateProvider.autoDispose<bool>((_) => false);

/// Says that a notebook could not be made.
void showCantCreateNotebook(BuildContext context) {
  ScaffoldMessenger.of(context).showSnackBar(
    const SnackBar(
      content: Text("Couldn't create a notebook — check your connection."),
    ),
  );
}

/// Gets everything a conversation needs, then makes a notebook and goes
/// straight into a live conversation in it: stopping on the way leaves no
/// empty notebook behind. [prepared] skips the first part. False when one is
/// already being made, the person stopped, or it could not be made (said in a
/// snackbar).
Future<bool> openNewNotebook(
  BuildContext context,
  WidgetRef ref, {
  bool offTheRecord = false,
  bool prepared = false,
}) async {
  if (ref.read(creatingNotebookProvider)) return false;
  ref.read(creatingNotebookProvider.notifier).state = true;

  if (!prepared) {
    final creating = ref.read(creatingNotebookProvider.notifier);
    var ready = false;
    try {
      ready = await prepareForConversation(context, ref,
          stillWanted: () => context.mounted);
    } finally {
      if (!ready && context.mounted) creating.state = false;
    }
    if (!ready || !context.mounted) return false;
  }

  Notebook? notebook;
  try {
    notebook = await ref.read(supabaseServiceProvider).createNotebook();
  } catch (_) {
    notebook = null;
  }
  if (!context.mounted) return false;

  if (notebook == null) {
    ref.read(creatingNotebookProvider.notifier).state = false;
    showCantCreateNotebook(context);
    return false;
  }

  context.go('/notebook/${notebook.id}?start=true'
      '${offTheRecord ? '&offrecord=true' : ''}');
  return true;
}
