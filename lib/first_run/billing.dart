import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

import '../env.dart';
import '../providers/auth_provider.dart';
import '../providers/supabase_provider.dart';
import 'first_run.dart';

enum PlanKind { yearly, monthly }

/// What a plan costs, as Stripe has it.
@immutable
class Price {
  const Price({required this.cents, required this.currency});

  final int cents;
  final String currency;

  String get text =>
      _money((cents / 100).toStringAsFixed(cents % 100 == 0 ? 0 : 2));

  /// A year's price by the month, rounded up so it never says too little.
  String get byMonth => _money(((cents / 12).ceil() / 100).toStringAsFixed(2));

  String _money(String amount) =>
      currency == 'usd' ? r'$' + amount : '$amount ${currency.toUpperCase()}';
}

typedef Plans = Map<PlanKind, Price>;

/// Lumen's plans, bought on Stripe's own page in Safari
/// (supabase/functions/billing). The app never sees a card number, and it
/// takes the server's word, not the browser's, for what was paid.
class BillingService {
  BillingService(this._client);
  final SupabaseClient _client;

  Future<Map<String, dynamic>> _ask(String action,
      [Map<String, dynamic> more = const {}]) async {
    final response = await _client.functions
        .invoke('billing', body: {'action': action, ...more});
    return Map<String, dynamic>.from(response.data as Map);
  }

  Future<Plans> plans() async {
    final data = await _ask('plans');
    Price price(String key) {
      final p = data[key] as Map;
      return Price(
          cents: p['amount'] as int, currency: p['currency'] as String);
    }

    return {
      PlanKind.yearly: price('yearly'),
      PlanKind.monthly: price('monthly'),
    };
  }

  /// Stripe's page for [plan], to open in Safari.
  Future<Uri> checkout(PlanKind plan) async =>
      Uri.parse((await _ask('checkout', {'plan': plan.name}))['url'] as String);

  /// Stripe's page for changing or cancelling the plan.
  Future<Uri> portal() async =>
      Uri.parse((await _ask('portal'))['url'] as String);

  Future<bool> hasPlan() async => await _client.rpc('has_plan') == true;

  /// Moves the plan a guest paid for to the account now signed in.
  Future<void> claim(String guestToken) async {
    await _ask('claim', {'guest_token': guestToken});
  }
}

final billingProvider = Provider<BillingService>(
    (ref) => BillingService(ref.watch(supabaseClientProvider)));

/// Prices as the server has them.
final plansProvider = FutureProvider.autoDispose<Plans>(
    (ref) => ref.read(billingProvider).plans());

/// Opens Stripe's page outside the app; tests substitute it.
final openPaymentPageProvider = Provider<Future<bool> Function(Uri)>(
    (_) => (uri) => launchUrl(uri, mode: LaunchMode.externalApplication));

/// Whether this phone may be offered a plan: the build has billing on, and
/// Apple lets an app of this storefront link out to pay (the United States).
final billingOfferedProvider = FutureProvider<bool>((ref) async {
  if (!Env.billingEnabled) return false;
  try {
    final country = await const MethodChannel('lumen/store')
        .invokeMethod<String>('storefront');
    return country == 'USA' || (country == null && !kReleaseMode);
  } catch (_) {
    return !kReleaseMode;
  }
});

/// Whether the account has a plan, or none is asked for. A failed check lets
/// them in: a bad connection never locks a paying person out.
final mayTalkProvider = FutureProvider<bool>((ref) async {
  final account = ref.watch(authProvider.select((a) => a.valueOrNull?.id));
  if (account == null || !await ref.watch(billingOfferedProvider.future)) {
    return true;
  }
  await claimGuestPlan(ref.read(firstRunProvider), ref.read(billingProvider));
  try {
    return await ref.read(billingProvider).hasPlan();
  } catch (_) {
    return true;
  }
});

/// Moves what a guest paid for to the account that is now signed in. Safe to
/// call again: the token is kept until the server has answered.
Future<void> claimGuestPlan(FirstRun run, BillingService billing) async {
  final token = run.guestToken;
  if (token == null || run.isGuest) return;
  for (var attempt = 0; attempt < 3; attempt++) {
    try {
      await billing.claim(token);
      run.claimed();
      return;
    } catch (error) {
      debugPrint('Plan not moved yet: ${error.runtimeType}');
      await Future<void>.delayed(Duration(seconds: 1 + attempt));
    }
  }
}
