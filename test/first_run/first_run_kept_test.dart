// A finished first conversation waits on the phone for an account: for a day,
// and no longer than it takes to save it.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:lumen/first_run/first_run.dart';
import 'package:lumen/first_run/first_run_store.dart';
import 'package:lumen/first_run/guest_conversation.dart';
import 'package:lumen/logic/turn_state.dart';
import 'package:lumen/screens/first_run/first_card_screen.dart';
import 'package:lumen/screens/first_run/first_conversation_screen.dart';
import 'package:lumen/theme/lumen_theme.dart';

class _Store implements FirstRunStore {
  String? value;
  @override
  Future<String?> read() async => value;
  @override
  Future<void> write(String value) async => this.value = value;
  @override
  Future<void> clear() async => value = null;
}

const _card = FirstCard(title: 'Dad', summary: 's', question: 'q');
const _turns = [
  ConversationTurn(
    turnId: 't1',
    role: Speaker.user,
    text: 'I miss my dad',
    createdAt: '2026-12-23T10:00:00.000',
  ),
];

/// A first conversation as the screen sees it.
class _Talk extends ChangeNotifier implements GuestConversation {
  _Talk(this.phase, {this.hasMic = true});
  @override
  GuestPhase phase;
  @override
  final bool said = false;
  @override
  final bool hasMic;
  @override
  final List<GuestLine> lines = [];
  @override
  Duration get left => const Duration(minutes: 3);
  @override
  double get fraction => 1;
  @override
  bool get speaking => false;
  @override
  Future<void> start() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late _Store store;
  setUp(() => store = _Store());

  test('closed and opened again, it is all there', () async {
    FirstRun(null, store: store).finished(_card, _turns);
    await pumpEventQueue();
    final again = FirstRun(null, store: store, saved: store.value);
    expect(again.card!.title, 'Dad');
    expect(again.card!.question, 'q');
    final turn = again.turns.single;
    expect((turn.turnId, turn.role, turn.text, turn.createdAt),
        ('t1', Speaker.user, 'I miss my dad', '2026-12-23T10:00:00.000'));
    expect(again.paid, isFalse);
  });

  test('after a day it is deleted, and a plan paid for is not', () async {
    FirstRun(null, store: store)
      ..finished(_card, _turns)
      ..markPaid();
    await pumpEventQueue();
    final old = jsonDecode(store.value!) as Map<String, dynamic>;
    old['endedAt'] =
        DateTime.now().subtract(const Duration(hours: 25)).toIso8601String();
    final again = FirstRun(null, store: store, saved: jsonEncode(old));
    await pumpEventQueue();
    expect(again.turns, isEmpty);
    expect(again.card, isNull);
    expect(again.paid, isTrue);
    expect(store.value, isNot(contains('miss my dad')));
  });

  test('saved or let go, nothing is left', () async {
    final run = FirstRun(null, store: store)..finished(_card, _turns);
    await pumpEventQueue();
    expect(store.value, isNotNull);
    run.clear();
    await pumpEventQueue();
    expect(store.value, isNull);
  });

  test('what cannot be read is dropped', () async {
    store.value = '{"card": 3';
    final run = FirstRun(null, store: store, saved: store.value);
    await pumpEventQueue();
    expect(run.turns, isEmpty);
    expect(store.value, isNull);
  });

  Future<void> mount(WidgetTester tester, Widget screen,
      {FirstRun? run, GuestConversation? talk}) async {
    tester.view
      ..physicalSize = const Size(390, 844)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final router = GoRouter(initialLocation: '/at', routes: [
      GoRoute(path: '/at', builder: (_, __) => screen),
      GoRoute(path: '/welcome', builder: (_, __) => const Text('/welcome')),
    ]);
    addTearDown(router.dispose);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        firstRunProvider.overrideWithValue(run ?? FirstRun(null)),
        if (talk != null)
          guestConversationProvider.overrideWith((_) => talk as _Talk),
      ],
      child:
          MaterialApp.router(theme: LumenTheme.light(), routerConfig: router),
    ));
    await _frames(tester);
  }

  testWidgets('not now, on the card, lets it go', (tester) async {
    final run = FirstRun(null)..finished(_card, _turns);
    await mount(tester, const FirstCardScreen(), run: run);
    await tester.ensureVisible(find.byKey(const Key('cardNotNow')));
    await tester.tap(find.byKey(const Key('cardNotNow')));
    await _frames(tester);
    expect(run.turns, isNotEmpty, reason: 'asked first');
    await tester.tap(find.byKey(const Key('finishHere')));
    await _frames(tester);
    expect(run.turns, isEmpty);
    expect(find.text('/welcome'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('before a word is said there is a way out', (tester) async {
    await mount(tester, const FirstConversationScreen(),
        talk: _Talk(GuestPhase.talking));
    expect(find.byKey(const Key('firstFinish')), findsNothing);
    await tester.tap(find.byKey(const Key('firstLeave')));
    await _frames(tester);
    expect(find.text('/welcome'), findsOneWidget);
  });

  testWidgets('silence is not called a lost connection', (tester) async {
    await mount(tester, const FirstConversationScreen(),
        talk: _Talk(GuestPhase.quiet));
    expect(find.text("I didn't catch anything."), findsOneWidget);
    expect(find.textContaining("couldn't connect"), findsNothing);
    await tester.tap(find.text('Maybe later'));
    await _frames(tester);
    expect(find.text('/welcome'), findsOneWidget);
  });

  testWidgets('Lumen being down is not blamed on the connection',
      (tester) async {
    await mount(tester, const FirstConversationScreen(),
        talk: _Talk(GuestPhase.unavailable));
    expect(find.textContaining("isn't your connection"), findsOneWidget);
    expect(find.textContaining('check your connection'), findsNothing);
    expect(find.text('Try again'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('without the microphone the typing row is open', (tester) async {
    await mount(tester, const FirstConversationScreen(),
        talk: _Talk(GuestPhase.talking, hasMic: false));
    expect(find.byType(TextField), findsOneWidget);
    expect(find.byTooltip('Talk instead'), findsNothing);
    expect(find.byKey(const Key('firstLeave')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}

Future<void> _frames(WidgetTester tester) async {
  for (var i = 0; i < 60; i++) {
    await tester.pump(const Duration(milliseconds: 16));
  }
}
