import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/notebook.dart';
import 'auth_provider.dart';
import 'supabase_provider.dart';

/// The user's notebooks for the dashboard grid, newest session first.
/// autoDispose so each return to the dashboard re-fetches fresh counts.
final notebooksProvider = FutureProvider.autoDispose<List<Notebook>>((ref) {
  // Another account has another list. Only the id: a new event for the same
  // account reads nothing again.
  ref.watch(authProvider.select((user) => user.valueOrNull?.id));
  return ref.watch(supabaseServiceProvider).listNotebooks();
});
