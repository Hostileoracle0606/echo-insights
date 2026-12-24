import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../models/notebook.dart';
import '../../providers/supabase_provider.dart';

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

/// Makes a notebook and goes straight into a live conversation in it. False
/// when one is already being made, or when it could not be (said in a
/// snackbar).
Future<bool> openNewNotebook(
  BuildContext context,
  WidgetRef ref, {
  bool offTheRecord = false,
}) async {
  if (ref.read(creatingNotebookProvider)) return false;
  ref.read(creatingNotebookProvider.notifier).state = true;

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
