import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../providers/supabase_provider.dart';

/// One line on the home screen while Mem0 recall is paused for this user: an
/// erasure of their Mem0 notes failed too often and needs fixing by hand
/// (mem0_recall_status). Nothing otherwise, and nothing with Mem0 off. Asks
/// again whenever the app comes back to the foreground, so the line goes
/// once the erasure is resolved; a change of account re-asks by itself.
class Mem0PausedNotice extends ConsumerStatefulWidget {
  const Mem0PausedNotice({super.key});

  static const message = "Memory recall is paused; we're looking into it.";

  @override
  ConsumerState<Mem0PausedNotice> createState() => _Mem0PausedNoticeState();
}

class _Mem0PausedNoticeState extends ConsumerState<Mem0PausedNotice> {
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onResume: () => ref.invalidate(mem0RecallPausedProvider),
    );
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final paused = ref.watch(mem0RecallPausedProvider).valueOrNull ?? false;
    if (!paused) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
      child: Semantics(
        liveRegion: true,
        child: Text(Mem0PausedNotice.message,
            style: Theme.of(context).textTheme.bodySmall),
      ),
    );
  }
}
