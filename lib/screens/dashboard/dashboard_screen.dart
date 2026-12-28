import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../crypto_ui/key_gate.dart';
import '../../crypto_ui/recovery_words.dart';
import '../../logic/relative_time.dart';
import '../../logic/timing_marks.dart';
import '../../models/notebook.dart';
import '../../providers/auth_provider.dart';
import '../../providers/notebooks_provider.dart';
import '../../providers/timing_provider.dart';
import '../../theme/lumen_colors.dart';
import '../../theme/lumen_text.dart';
import '../../widgets/delete_session.dart';
import '../../widgets/finishing_up.dart';
import '../../widgets/lumen_ui.dart';
import '../../widgets/transcript_retention.dart';
import '../privacy/shared_log_screen.dart';
import '../setup/first_setup_prompt.dart';
import 'mem0_paused_notice.dart';
import 'open_new_notebook.dart';
import 'privacy_sheet.dart';

/// Today / This week / Earlier, by the session's start date in the user's
/// local day. started_at arrives in UTC: compared as UTC, an evening session
/// west of UTC fell on "tomorrow" and dropped out of Today.
@visibleForTesting
String notebookGroup(DateTime startedAt, DateTime now) {
  final localNow = now.toLocal();
  final local = startedAt.toLocal();
  final today = DateTime(localNow.year, localNow.month, localNow.day);
  final day = DateTime(local.year, local.month, local.day);
  if (day == today) return 'Today';
  if (now.difference(startedAt).inDays < 7) return 'This week';
  return 'Earlier';
}

/// Home: a greeting in the serif, ending in the light, over the user's
/// notebooks grouped by when they were started, with "New notebook" at the
/// bottom.
class DashboardScreen extends ConsumerWidget {
  const DashboardScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Stack(
      children: [
        _page(context, ref),
        // A new phone with no key asks for the recovery phrase at once.
        const KeyRestorePrompt(),
        // A new account with no key is guided to its first conversation.
        const FirstSetupPrompt(),
        // The one way into privacy: app lock, quiet mode, transcripts, export.
        const Positioned(
          top: 0,
          right: 12,
          child: SafeArea(
            child: Material(
              type: MaterialType.transparency,
              child: PrivacyButton(),
            ),
          ),
        ),
      ],
    );
  }

  Widget _page(BuildContext context, WidgetRef ref) {
    final colors = context.lumenColors;
    final name = ref.watch(displayNameProvider);
    final notebooks = ref.watch(notebooksProvider);

    return Scaffold(
      backgroundColor: colors.paper,
      body: SafeArea(
        child: notebooks.when(
          loading: () => Center(
            child: CircularProgressIndicator(color: colors.amber),
          ),
          error: (_, __) => _message(
            context,
            "Couldn't load your notebooks.\n"
            'Check your connection and try again.',
            onRetry: () => ref.invalidate(notebooksProvider),
          ),
          data: (list) {
            final isEmpty = list.isEmpty;
            final greeting = isEmpty
                ? (name.isEmpty
                    ? 'Welcome to Lumen'
                    : 'Welcome to Lumen, $name')
                : (name.isEmpty ? 'Welcome back' : 'Welcome back, $name');
            final totalEntities =
                list.fold<int>(0, (sum, nb) => sum + nb.entityCount);
            // The first time notebooks show, the home screen is usable.
            final timing = ref.read(timingMarksProvider);
            if (timing.enabled) {
              WidgetsBinding.instance.addPostFrameCallback(
                (_) => timing.markOnce('home_interactive', fields: {
                  'count': list.length,
                  'size': entityCountBucket(totalEntities),
                }),
              );
            }
            final subtitle = isEmpty
                ? null
                : '${list.length} ${list.length == 1 ? 'session' : 'sessions'}'
                    ' · $totalEntities ${totalEntities == 1 ? 'entity' : 'entities'}';

            // Big hero crowns the top; notebooks scroll below it; New is docked.
            return Column(
              children: [
                RetentionOffer(
                  completedSessions:
                      list.where((nb) => nb.endedAt != null).length,
                ),
                _Greeting(greeting: greeting, subtitle: subtitle),
                const Mem0PausedNotice(),
                if (!isEmpty)
                  const WordsReminder(
                      padding: EdgeInsets.fromLTRB(24, 0, 24, 12)),
                Expanded(
                  child: isEmpty
                      ? _emptyHint(context)
                      : _cardsList(context, colors, list),
                ),
                const _NewNotebookButton(),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _cardsList(
    BuildContext context,
    LumenColors colors,
    List<Notebook> list,
  ) {
    final now = DateTime.now();
    final groups = <String, List<Notebook>>{};
    for (final notebook in list) {
      groups
          .putIfAbsent(
              notebookGroup(notebook.startedAt, now), () => <Notebook>[])
          .add(notebook);
    }

    final children = <Widget>[];
    for (final label in const ['Today', 'This week', 'Earlier']) {
      final group = groups[label];
      if (group == null || group.isEmpty) continue;
      children.add(_sectionLabel(label, colors));
      children.addAll(group.map((nb) => _NotebookCard(notebook: nb)));
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(24, 6, 24, 14),
      children: children,
    );
  }

  Widget _emptyHint(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
        child: Align(
          alignment: Alignment.topLeft,
          child: Text(
            'Each conversation becomes a notebook.\n'
            'Tap New notebook below to start your first.',
            style: lumenText(context, size: 17),
          ),
        ),
      );

  Widget _sectionLabel(String label, LumenColors colors) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(0, 14, 0, 10),
      child: Text(
        label,
        style: LumenText.eyebrow(colors.mutedForeground),
      ),
    );
  }

  Widget _message(
    BuildContext context,
    String text, {
    required VoidCallback onRetry,
  }) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              text,
              textAlign: TextAlign.center,
              style: lumenText(context, size: 17),
            ),
            const SizedBox(height: 20),
            LumenButton(
              key: const Key('retryNotebooks'),
              label: 'Try again',
              onPressed: onRetry,
            ),
          ],
        ),
      ),
    );
  }
}

/// One notebook: its title, what it was about and when.
class _NotebookCard extends StatelessWidget {
  const _NotebookCard({required this.notebook});
  final Notebook notebook;

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    final live = notebook.endedAt == null;
    final entityWord = notebook.entityCount == 1 ? 'entity' : 'entities';
    final when = live ? 'live now' : relativeTime(notebook.startedAt);
    final summary = notebook.summary?.trim();
    return Padding(
      padding: const EdgeInsets.only(bottom: 19),
      child: LumenCard(
        padding: const EdgeInsets.fromLTRB(22, 18, 14, 20),
        onTap: () => context.go('/notebook/${notebook.id}'),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                if (live) ...[const LightDot(), const SizedBox(width: 9)],
                Expanded(
                  child: Text(
                    notebook.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: lumenTitle(context, size: 24).copyWith(height: 1.2),
                  ),
                ),
                _NotebookMenu(notebookId: notebook.id, colors: colors),
              ],
            ),
            if (summary != null && summary.isNotEmpty) ...[
              const SizedBox(height: 6),
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: Text(
                  summary,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: lumenText(context, height: 1.45),
                ),
              ),
            ],
            const SizedBox(height: 11),
            Text(
              '$when · ${notebook.entityCount} $entityWord',
              style: lumenText(context,
                  size: 13, height: 1.3, color: colors.youLabel),
            ),
            // LM-103: its card is still being made in the background.
            FinishingUpNote(notebookId: notebook.id),
          ],
        ),
      ),
    );
  }
}

/// The notebook's overflow menu: "What Lumen shared" (LM-57) and "Delete
/// this session" (LM-48).
class _NotebookMenu extends ConsumerWidget {
  const _NotebookMenu({required this.notebookId, required this.colors});

  final String notebookId;
  final LumenColors colors;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return SizedBox.square(
      dimension: 32,
      child: PopupMenuButton<String>(
        tooltip: 'Notebook options',
        padding: EdgeInsets.zero,
        iconSize: 22,
        icon: Icon(Icons.more_horiz_rounded, color: colors.mutedForeground),
        onSelected: (choice) => choice == 'shared'
            ? unawaited(showSharedLog(context, notebookId: notebookId))
            : unawaited(confirmAndDeleteSession(context, ref, notebookId)),
        itemBuilder: (_) => [
          const PopupMenuItem<String>(
            value: 'shared',
            child: Text('What Lumen shared'),
          ),
          PopupMenuItem<String>(
            value: 'delete',
            child: Text(
              'Delete this session',
              style: TextStyle(color: colors.destructive),
            ),
          ),
        ],
      ),
    );
  }
}

/// The docked "New notebook" button. While a notebook is being made (by it, or
/// by setup from home) it ignores taps and swaps its icon+label for a small
/// spinner, so a double-tap can't fire two inserts.
class _NewNotebookButton extends ConsumerWidget {
  const _NewNotebookButton();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final creating = ref.watch(creatingNotebookProvider);
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 10, 24, 0),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          LumenButton(
            key: const Key('newNotebookButton'),
            label: 'New notebook',
            icon: Icons.add_rounded,
            busy: creating,
            onPressed: () => openNewNotebook(context, ref),
          ),
          const SizedBox(height: 4),
          // Chosen before starting (LM-50): nothing in it is saved.
          LumenLink(
            key: const Key('newOffTheRecordButton'),
            label: 'Start off the record',
            onPressed: creating
                ? null
                : () => openNewNotebook(context, ref, offTheRecord: true),
          ),
        ],
      ),
    );
  }
}

/// "Lumen" and the greeting, settling into place as the screen opens.
class _Greeting extends StatefulWidget {
  const _Greeting({required this.greeting, required this.subtitle});

  final String greeting;
  final String? subtitle;

  @override
  State<_Greeting> createState() => _GreetingState();
}

class _GreetingState extends State<_Greeting>
    with SingleTickerProviderStateMixin {
  late final AnimationController _entrance;

  @override
  void initState() {
    super.initState();
    // Not lazily: under Reduce Motion it would first be made in dispose.
    _entrance = AnimationController(vsync: this, duration: Entrance.duration)
      ..forward();
  }

  @override
  void dispose() {
    _entrance.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Entrance(
        entrance: MediaQuery.disableAnimationsOf(context)
            ? kAlwaysCompleteAnimation
            : _entrance,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 10, 24, 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SizedBox(width: double.infinity),
              const Rise(child: DottedTitle('Lumen', size: 24)),
              SizedBox(height: isShortPhone(context) ? 18 : 34),
              Rise(
                order: 1,
                child: Semantics(
                  header: true,
                  child: DottedTitle(widget.greeting, size: 50, maxLines: 3),
                ),
              ),
              if (widget.subtitle != null) ...[
                const SizedBox(height: 12),
                Rise(
                  order: 2,
                  child: Text(widget.subtitle!, style: lumenText(context)),
                ),
              ],
            ],
          ),
        ),
      );
}
