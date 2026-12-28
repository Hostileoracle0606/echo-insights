import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../first_run/billing.dart';
import '../../first_run/first_run.dart';
import '../../privacy/links.dart';
import '../../theme/lumen_colors.dart';
import '../../widgets/lumen_ui.dart';
import 'leave_first_conversation.dart';

/// The plans, offered after the first card, and to an account without one.
/// Payment happens on Stripe's page in Safari; coming back, the server is
/// asked whether it went through.
class PaywallScreen extends ConsumerStatefulWidget {
  const PaywallScreen({super.key, this.forAccount = false});

  /// Someone signed in, before a conversation: pops with true once there is a
  /// plan. Otherwise it is the guest's step before making an account.
  final bool forAccount;

  @override
  ConsumerState<PaywallScreen> createState() => _PaywallScreenState();
}

class _PaywallScreenState extends ConsumerState<PaywallScreen>
    with WidgetsBindingObserver {
  PlanKind _plan = PlanKind.yearly;
  bool _busy = false;

  /// Stripe's page was opened and nothing has been heard back yet.
  bool _away = false;
  String? _message;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _away) unawaited(_check());
  }

  Future<void> _pay() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      if (!widget.forAccount) await ref.read(firstRunProvider).ensureGuest();
      final page = await ref.read(billingProvider).checkout(_plan);
      _away = await ref.read(openPaymentPageProvider)(page);
      if (!_away) throw StateError('not opened');
    } catch (_) {
      _say("The payment page wouldn't open. Please try again.");
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Stripe tells the server a moment after it tells the person.
  Future<void> _check() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    var asked = false;
    for (var attempt = 0; attempt < 6 && mounted; attempt++) {
      try {
        if (await ref.read(billingProvider).hasPlan()) return _done();
        asked = true;
      } catch (_) {}
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    if (!mounted) return;
    setState(() => _busy = false);
    _say(asked
        ? 'No payment has come through yet. If you have just paid, give it a '
            'moment and tap Restore.'
        : "Lumen couldn't check your payment. Please check your connection.");
  }

  void _done() {
    if (!mounted) return;
    _away = false;
    if (widget.forAccount) {
      ref.invalidate(mayTalkProvider);
      Navigator.of(context).pop(true);
    } else {
      ref.read(firstRunProvider).markPaid();
      context.go('/first/save');
    }
  }

  void _say(String message) {
    if (mounted) setState(() => _message = message);
  }

  void _restore() {
    // A plan already paid for belongs to an account, unless this phone's
    // guest paid a moment ago.
    if (widget.forAccount || _away) {
      unawaited(_check());
    } else {
      context.push('/auth/login');
    }
  }

  Future<void> _notNow() async {
    if (widget.forAccount) return Navigator.of(context).pop(false);
    await leaveFirstConversation(context, ref, stay: 'See the plans again');
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    final plans = ref.watch(plansProvider);
    final prices = plans.valueOrNull;
    final price = prices?[_plan];
    final small = lumenText(context, size: 13, height: 19 / 13);
    return Scaffold(
      body: LumenPage(
        safeTop: MediaQuery.paddingOf(context).top,
        topPadding: 12,
        top: [
          Semantics(
            header: true,
            child: Text("Let's keep talking.", style: lumenTitle(context)),
          ),
          const SizedBox(height: 12),
          Text(
            widget.forAccount
                ? 'A plan lets us talk whenever you like.'
                : 'Your first conversation was a beginning. '
                    'Lumen can be here for the next one, too.',
            style: lumenText(context),
          ),
        ],
        middle: const Padding(
          padding: EdgeInsets.symmetric(horizontal: 24, vertical: 24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            spacing: 16,
            children: [
              _Benefit('Come back whenever you like',
                  'Talk or type, on a good day or a hard one.'),
              _Benefit('Pick up where you left off',
                  'Lumen remembers who and what matters.'),
              _Benefit('See how it all connects',
                  'Your map grows. You choose what stays.'),
            ],
          ),
        ),
        bottom: [
          if (plans.hasError)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: LumenButton(
                label: 'Show the plans',
                kind: LumenButtonKind.light,
                onPressed: () => ref.invalidate(plansProvider),
              ),
            )
          else
            for (final kind in PlanKind.values)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: _PlanCard(
                  key: Key('plan_${kind.name}'),
                  kind: kind,
                  price: prices?[kind],
                  picked: kind == _plan,
                  onTap: () => setState(() => _plan = kind),
                ),
              ),
          const SizedBox(height: 8),
          LumenButton(
            key: const Key('pay'),
            label: 'Continue to payment',
            trailing: Icons.open_in_new_rounded,
            busy: _busy,
            onPressed: price == null ? null : _pay,
          ),
          const SizedBox(height: 10),
          Semantics(
            liveRegion: true,
            child: Text(
              _message ??
                  (price == null
                      ? 'Opens Stripe in Safari.'
                      : 'Opens Stripe in Safari. Renews at ${price.text} a '
                          '${_plan == PlanKind.yearly ? 'year' : 'month'} '
                          'until you cancel. You can cancel any time.'),
              textAlign: TextAlign.center,
              style:
                  _message == null ? small : small.copyWith(color: colors.ink),
            ),
          ),
          Wrap(
            alignment: WrapAlignment.center,
            children: [
              LumenLink(
                  key: const Key('notNow'),
                  label: 'Not now',
                  onPressed: _notNow),
              LumenLink(
                  key: const Key('restore'),
                  label: 'Restore',
                  onPressed: _restore),
              if (termsUrl.isNotEmpty)
                LumenLink(label: 'Terms', onPressed: () => openLink(termsUrl)),
              if (privacyUrl.isNotEmpty)
                LumenLink(
                    label: 'Privacy', onPressed: () => openLink(privacyUrl)),
            ],
          ),
        ],
      ),
    );
  }
}

class _Benefit extends StatelessWidget {
  const _Benefit(this.title, this.body);
  final String title;
  final String body;

  @override
  Widget build(BuildContext context) {
    final style = lumenText(context, height: 1.45);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Padding(
          padding: EdgeInsets.only(top: 3),
          child: Icon(Icons.check_rounded, size: 18, color: Color(0xFFC26A12)),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title,
                  style: style.copyWith(
                      fontWeight: FontWeight.w600,
                      color: context.lumenColors.ink)),
              Text(body, style: style),
            ],
          ),
        ),
      ],
    );
  }
}

class _PlanCard extends StatelessWidget {
  const _PlanCard({
    super.key,
    required this.kind,
    required this.price,
    required this.picked,
    required this.onTap,
  });

  final PlanKind kind;
  final Price? price;
  final bool picked;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = context.lumenColors;
    final yearly = kind == PlanKind.yearly;
    final price = this.price;
    return Pressable(
      selected: picked,
      onPressed: onTap,
      child: Container(
        constraints: const BoxConstraints(minHeight: 72),
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
        decoration: BoxDecoration(
          color: colors.card,
          borderRadius: BorderRadius.circular(22),
          border:
              Border.all(color: picked ? colors.ink : colors.border, width: 2),
        ),
        child: Row(children: [
          Container(
            width: 22,
            height: 22,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(
                color: picked ? colors.amber : LumenMic.offFill,
                width: picked ? 7 : 2,
              ),
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(yearly ? 'Yearly' : 'Monthly',
                    style: lumenText(context,
                        size: 17,
                        height: 23 / 17,
                        weight: FontWeight.w600,
                        color: colors.ink)),
                Text(
                  !yearly
                      ? 'Billed every month'
                      : price == null
                          ? 'Billed every year'
                          : 'About ${price.byMonth} a month',
                  style: lumenText(context, size: 14, height: 19 / 14),
                ),
              ],
            ),
          ),
          Text(price?.text ?? '…',
              style:
                  lumenSerif(context, size: 24, height: 1, color: colors.ink)),
        ]),
      ),
    );
  }
}
