import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../providers/supabase_provider.dart';

/// One line on the home screen while Mem0 recall is paused for this user: an
/// erasure of their Mem0 notes failed too often and needs fixing by hand
/// (mem0_recall_status). Nothing otherwise, and nothing with Mem0 off.
class Mem0PausedNotice extends ConsumerWidget {
  const Mem0PausedNotice({super.key});

  static const message = "Memory recall is paused; we're looking into it.";

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final paused = ref.watch(mem0RecallPausedProvider).valueOrNull ?? false;
    if (!paused) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
      child: Semantics(
        liveRegion: true,
        child: Text(message, style: Theme.of(context).textTheme.bodySmall),
      ),
    );
  }
}
