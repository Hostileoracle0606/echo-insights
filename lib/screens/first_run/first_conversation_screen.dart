import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../first_run/guest_conversation.dart';
import '../../logic/turn_state.dart' show Speaker;
import '../../theme/lumen_colors.dart';
import '../../theme/lumen_text.dart';
import '../../widgets/lumen_ui.dart';

/// The first conversation, before there is an account: Lumen, about three
/// minutes, and a ring round the microphone that empties as they pass.
class FirstConversationScreen extends ConsumerStatefulWidget {
  const FirstConversationScreen({super.key});

  @override
  ConsumerState<FirstConversationScreen> createState() =>
      _FirstConversationScreenState();
}

class _FirstConversationScreenState
    extends ConsumerState<FirstConversationScreen> with WidgetsBindingObserver {
  final _typed = TextEditingController();
  bool _typing = false;

  /// Paused to type, so that sending or closing carries on listening.
  bool _pausedToType = false;

  GuestConversation get _talk => ref.read(guestConversationProvider);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_talk.start());
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _typed.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Nobody is recorded while the app is out of sight.
    if (state == AppLifecycleState.paused &&
        _talk.phase == GuestPhase.talking) {
      _talk.togglePause();
    }
  }

  void _toggleTyping() {
    setState(() => _typing = !_typing);
    if (_typing && _talk.phase == GuestPhase.talking) {
      _talk.togglePause();
      _pausedToType = true;
    } else if (!_typing) {
      _listenAgain();
    }
  }

  void _listenAgain() {
    if (_pausedToType && _talk.phase == GuestPhase.paused) _talk.togglePause();
    _pausedToType = false;
  }

  void _send() {
    if (_typed.text.trim().isEmpty) return;
    _talk.type(_typed.text);
    _typed.clear();
    unawaited(HapticFeedback.lightImpact());
    if (!_talk.hasMic) return;
    setState(() => _typing = false);
    _listenAgain();
  }

  void _again() {
    ref.invalidate(guestConversationProvider);
    unawaited(ref.read(guestConversationProvider).start());
  }

  @override
  Widget build(BuildContext context) {
    final talk = ref.watch(guestConversationProvider);
    final phase = talk.phase;
    final stopped = phase == GuestPhase.failed ||
        phase == GuestPhase.unavailable ||
        phase == GuestPhase.quiet ||
        phase == GuestPhase.usedUp;
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            Expanded(
              child: AnimatedSwitcher(
                duration: MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : const Duration(milliseconds: 500),
                child: stopped
                    ? _Stopped(phase)
                    : talk.lines.isEmpty
                        ? const _Question()
                        : _Lines(lines: talk.lines),
              ),
            ),
            Padding(
              padding: EdgeInsets.fromLTRB(24, 12, 24,
                  MediaQuery.viewInsetsOf(context).bottom > 0 ? 16 : 46),
              child: _bottom(context, talk),
            ),
          ],
        ),
      ),
    );
  }

  Widget _bottom(BuildContext context, GuestConversation talk) {
    switch (talk.phase) {
      case GuestPhase.done:
        return Column(children: [
          Text('That was your first conversation.',
              style: lumenText(context, size: 15)),
          const SizedBox(height: 16),
          LumenButton(
            key: const Key('seeCard'),
            label: 'See what Lumen wrote down',
            onPressed: () => context.go('/first/card'),
          ),
        ]);
      case GuestPhase.failed:
      case GuestPhase.unavailable:
        return Column(children: [
          LumenButton(label: 'Try again', onPressed: _again),
          const SizedBox(height: 6),
          LumenLink(
              label: 'Make an account instead',
              onPressed: () => context.go('/first/save')),
        ]);
      case GuestPhase.quiet:
        return Column(children: [
          LumenButton(label: 'Try again', onPressed: _again),
          const SizedBox(height: 6),
          LumenLink(label: 'Maybe later', onPressed: _leave),
        ]);
      case GuestPhase.usedUp:
        return LumenButton(
            label: 'Make an account',
            onPressed: () => context.go('/first/save'));
      case GuestPhase.connecting:
      case GuestPhase.talking:
      case GuestPhase.paused:
      case GuestPhase.writing:
        return _dock(context, talk);
    }
  }

  /// Nothing has been said yet, so there is nothing to keep.
  void _leave() => context.go('/welcome');

  /// Ends it: with a card once something has been said, and by leaving before.
  Widget _end(GuestConversation talk, {required bool live}) => talk.said
      ? IconButton(
          key: const Key('firstFinish'),
          tooltip: 'Finish here',
          onPressed: live ? () => unawaited(talk.finish()) : null,
          icon: const Icon(Icons.check_rounded, size: 24),
        )
      : IconButton(
          key: const Key('firstLeave'),
          tooltip: 'Leave',
          onPressed: _leave,
          icon: const Icon(Icons.close_rounded, size: 24),
        );

  Widget _dock(BuildContext context, GuestConversation talk) {
    final colors = context.lumenColors;
    final phase = talk.phase;
    final live = phase == GuestPhase.talking || phase == GuestPhase.paused;
    final typing = _typing || !talk.hasMic;
    final label = switch (phase) {
      GuestPhase.connecting => 'One moment',
      GuestPhase.writing => 'Lumen is writing it down',
      GuestPhase.paused when !typing => 'Paused',
      _ when talk.left <= const Duration(seconds: 25) => 'One last thought',
      _ when talk.left <= const Duration(seconds: 65) => 'About a minute left',
      _ when talk.speaking => 'Lumen is speaking',
      _ when typing => 'Take your time',
      _ => 'Listening',
    };
    return DockCard(
      minHeight: 144,
      gap: 20,
      label: Semantics(liveRegion: true, child: Text(label)),
      child: typing && live
          ? Row(children: [
              Expanded(
                child: TextField(
                  key: const Key('firstTyped'),
                  controller: _typed,
                  autofocus: true,
                  minLines: 1,
                  maxLines: 3,
                  textInputAction: TextInputAction.send,
                  onSubmitted: (_) => _send(),
                  onTapOutside: (_) {},
                  decoration: const InputDecoration(
                      hintText: 'Type to Lumen', isDense: true),
                ),
              ),
              IconButton(
                tooltip: 'Send',
                onPressed: _send,
                icon: Icon(Icons.arrow_upward_rounded, color: colors.youLabel),
              ),
              if (talk.hasMic)
                IconButton(
                  tooltip: 'Talk instead',
                  onPressed: _toggleTyping,
                  icon: const Icon(Icons.mic_none_rounded),
                )
              else
                _end(talk, live: live),
            ])
          : Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                IconButton(
                  key: const Key('firstType'),
                  tooltip: 'Type instead',
                  onPressed: live ? _toggleTyping : null,
                  icon: const Icon(Icons.keyboard_outlined, size: 24),
                ),
                const SizedBox(width: 36),
                Semantics(
                  button: true,
                  label: phase == GuestPhase.paused ? 'Carry on' : 'Pause',
                  excludeSemantics: true,
                  onTap: live ? talk.togglePause : null,
                  child: GestureDetector(
                    key: const Key('firstMic'),
                    onTap: live ? talk.togglePause : null,
                    child: LumenMic(
                      off: phase == GuestPhase.paused,
                      left: talk.fraction,
                    ),
                  ),
                ),
                const SizedBox(width: 36),
                _end(talk, live: live),
              ],
            ),
    );
  }
}

class _Question extends StatelessWidget {
  const _Question();

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(width: double.infinity),
            const SpeakerLabel.lumen(),
            Semantics(
              header: true,
              child: Text(
                // Broken as the introduction leaves it, so nothing jumps.
                "What's on\nyour mind today?",
                style: LumenText.display(
                        size: 43,
                        height: 1.1,
                        color: context.lumenColors.lumenBody)
                    .copyWith(letterSpacing: -1),
              ),
            ),
          ],
        ),
      );
}

class _Stopped extends StatelessWidget {
  const _Stopped(this.phase);
  final GuestPhase phase;

  String get _title => switch (phase) {
        GuestPhase.usedUp => "It's good to see you again.",
        GuestPhase.quiet => "I didn't catch anything.",
        _ => "Let's try that again.",
      };

  String get _body => switch (phase) {
        GuestPhase.usedUp =>
          "You've already had a first conversation on this phone. "
              'An account lets us carry on.',
        GuestPhase.quiet =>
          "That's all right. We can start again whenever you're ready, and "
              'you can type if that feels easier.',
        GuestPhase.unavailable =>
          "Something is wrong on my side. It isn't your connection. "
              'Please try again in a little while. Nothing you said was '
              'saved.',
        _ => "I couldn't connect just now. Please check your "
            'connection. Nothing you said was saved.',
      };

  @override
  Widget build(BuildContext context) => Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SizedBox(width: double.infinity),
              Semantics(
                header: true,
                liveRegion: true,
                child: Text(_title, style: lumenTitle(context)),
              ),
              const SizedBox(height: 12),
              Text(_body, style: lumenText(context, size: 17)),
            ],
          ),
        ),
      );
}

/// What has been said, the newest just above the dock.
class _Lines extends StatelessWidget {
  const _Lines({required this.lines});
  final List<GuestLine> lines;

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    return ShaderMask(
      shaderCallback: (box) => const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [Colors.transparent, Colors.black],
        stops: [0, .07],
      ).createShader(box),
      blendMode: BlendMode.dstIn,
      child: ListView.builder(
        reverse: true,
        padding: const EdgeInsets.fromLTRB(24, 24, 24, 16),
        itemCount: lines.length,
        itemBuilder: (context, i) {
          final line = lines[lines.length - 1 - i];
          final lumen = line.speaker == Speaker.assistant;
          return Padding(
            key: ValueKey(line.id),
            padding: const EdgeInsets.only(top: 24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                lumen ? const SpeakerLabel.lumen() : const SpeakerLabel.you(),
                Text(
                  line.text,
                  style: lumen
                      ? lumenSerif(context,
                          size: 24, height: 1.22, color: colors.lumenBody)
                      : lumenText(context,
                          size: 18, height: 1.45, color: colors.ink),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}
