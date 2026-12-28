// Plans: what they cost, paying for one as a guest, and who may talk.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:lumen/app.dart';
import 'package:lumen/first_run/billing.dart';
import 'package:lumen/first_run/first_run.dart';
import 'package:lumen/logic/turn_state.dart';
import 'package:lumen/providers/auth_provider.dart';
import 'package:lumen/screens/first_run/paywall_screen.dart';
import 'package:lumen/theme/lumen_theme.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show User;

class _Run extends FirstRun {
  _Run({this.token}) : super(null);
  String? token;
  @override
  String? get guestToken => token;
  @override
  Future<void> ensureGuest() async {}
  @override
  void claimed() => token = null;
}

class _Billing implements BillingService {
  bool paid = false;
  bool down = false;
  PlanKind? bought;
  final claims = <String>[];

  @override
  Future<Plans> plans() async => const {
        PlanKind.yearly: Price(cents: 5999, currency: 'usd'),
        PlanKind.monthly: Price(cents: 999, currency: 'usd'),
      };
  @override
  Future<Uri> checkout(PlanKind plan) async {
    bought = plan;
    return Uri.parse('https://checkout.stripe.com/x');
  }

  @override
  Future<bool> hasPlan() async => down ? throw StateError('down') : paid;
  @override
  Future<void> claim(String guestToken) async => claims.add(guestToken);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _user = User(
    id: 'u1',
    appMetadata: {},
    userMetadata: null,
    aud: 'authenticated',
    createdAt: '2026-12-23T00:00:00Z');

void main() {
  test('prices as people read them', () {
    expect(const Price(cents: 5999, currency: 'usd').text, r'$59.99');
    expect(const Price(cents: 6000, currency: 'usd').text, r'$60');
    expect(const Price(cents: 5999, currency: 'eur').text, '59.99 EUR');
    // Rounded up: it never says too little.
    expect(const Price(cents: 6001, currency: 'usd').byMonth, r'$5.01');
  });

  group('the plans page', () {
    late _Billing billing;
    late _Run run;
    late List<Uri> opened;

    Future<void> mount(WidgetTester tester) async {
      tester.view
        ..physicalSize = const Size(390, 844)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      billing = _Billing();
      run = _Run()
        ..finished(
            const FirstCard(title: 'Dad', summary: 's', question: 'q'), const [
          ConversationTurn(
              turnId: 't', role: Speaker.user, text: 'x', createdAt: '')
        ]);
      opened = [];
      final router = GoRouter(initialLocation: '/first/plans', routes: [
        GoRoute(
            path: '/first/plans', builder: (_, __) => const PaywallScreen()),
        for (final path in ['/first/save', '/welcome', '/auth/login'])
          GoRoute(path: path, builder: (_, __) => Text(path)),
      ]);
      addTearDown(router.dispose);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          billingProvider.overrideWithValue(billing),
          firstRunProvider.overrideWithValue(run),
          openPaymentPageProvider.overrideWithValue((uri) async {
            opened.add(uri);
            return true;
          }),
        ],
        child:
            MaterialApp.router(theme: LumenTheme.light(), routerConfig: router),
      ));
      await tester.pumpAndSettle();
    }

    Future<void> tap(WidgetTester tester, String key) async {
      await tester.ensureVisible(find.byKey(Key(key)));
      await tester.tap(find.byKey(Key(key)));
      await tester.pumpAndSettle();
    }

    void comeBack(WidgetTester tester) {
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.resumed
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
    }

    testWidgets('says what it costs, and pays for the plan picked',
        (tester) async {
      await mount(tester);
      expect(find.textContaining(r'Renews at $59.99 a year'), findsOneWidget);
      await tap(tester, 'plan_monthly');
      expect(find.textContaining(r'Renews at $9.99 a month'), findsOneWidget);
      await tap(tester, 'pay');
      expect(billing.bought, PlanKind.monthly);
      expect(opened.single.host, 'checkout.stripe.com');
    });

    testWidgets('back from Stripe, the server says whether it was paid',
        (tester) async {
      await mount(tester);
      await tap(tester, 'pay');

      comeBack(tester);
      await tester.pumpAndSettle(const Duration(seconds: 1));
      expect(find.textContaining('No payment has come through yet'),
          findsOneWidget);
      expect(run.paid, isFalse);

      billing.paid = true;
      await tap(tester, 'restore');
      expect(run.paid, isTrue);
      expect(find.text('/first/save'), findsOneWidget);
    });

    testWidgets('not now: finishing lets the conversation go', (tester) async {
      await mount(tester);
      await tap(tester, 'notNow');
      expect(find.text("That's all right."), findsOneWidget);
      await tap(tester, 'finishHere');
      expect(run.turns, isEmpty);
      expect(find.text('/welcome'), findsOneWidget);
    });
  });

  group('who may talk', () {
    Future<bool> ask(_Billing billing,
        {bool offered = true, User? user = _user, _Run? run}) async {
      final container = ProviderContainer(overrides: [
        authProvider.overrideWith((_) => Stream.value(user)),
        billingOfferedProvider.overrideWith((_) async => offered),
        billingProvider.overrideWithValue(billing),
        firstRunProvider.overrideWithValue(run ?? _Run()),
      ]);
      addTearDown(container.dispose);
      await container.read(authProvider.future);
      return container.read(mayTalkProvider.future);
    }

    test('an account with a plan, or one never asked for a plan', () async {
      expect(await ask(_Billing()), isFalse);
      expect(await ask(_Billing()..paid = true), isTrue);
      expect(await ask(_Billing(), offered: false), isTrue);
    });
    test('a check that fails never locks anyone out', () async {
      expect(await ask(_Billing()..down = true), isTrue);
    });
    test('what the guest paid for moves to the account first', () async {
      final billing = _Billing()..paid = true;
      final run = _Run(token: 'guest');
      await ask(billing, run: run);
      expect(billing.claims, ['guest']);
      expect(run.guestToken, isNull);
    });
  });

  group('where the first conversation leads', () {
    String? go(String at, {bool inn = false, bool turns = false}) =>
        authRedirect(isLoggedIn: inn, location: at, hasFirstTurns: turns);

    test('signed out', () {
      for (final at in ['/first', '/first/save']) {
        expect(go(at), isNull);
      }
      for (final at in ['/first/card', '/first/plans']) {
        expect(go(at), '/welcome', reason: 'nothing was said yet');
        expect(go(at, turns: true), isNull);
      }
    });
    test('signed in, the conversation is saved before anything else', () {
      expect(go('/auth/signup', inn: true, turns: true), '/first/keep');
      expect(go('/first/keep', inn: true, turns: true), isNull);
      expect(go('/first/keep', inn: true), '/dashboard');
      expect(go('/first/plans', inn: true), '/dashboard');
    });
  });
}
