import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show User;

import 'env.dart';
import 'first_run/first_run.dart';
import 'providers/auth_provider.dart';
import 'providers/key_setup_provider.dart';
import 'providers/login_notice_provider.dart';
import 'providers/password_recovery_provider.dart';
import 'providers/supabase_provider.dart';
import 'providers/voice_services_provider.dart';
import 'screens/auth/forgot_screen.dart';
import 'screens/auth/login_screen.dart';
import 'screens/auth/new_password_screen.dart';
import 'screens/auth/signup_screen.dart';
import 'screens/card/closing_card_screen.dart';
import 'screens/dashboard/dashboard_screen.dart';
import 'screens/first_run/first_card_screen.dart';
import 'screens/first_run/first_conversation_screen.dart';
import 'screens/first_run/keep_screen.dart';
import 'screens/first_run/paywall_screen.dart';
import 'screens/first_run/save_screen.dart';
import 'screens/journal/journal_screen.dart';
import 'screens/welcome/welcome_screen.dart';
import 'security/app_lock_gate.dart';
import 'services/intro_seen_store.dart';
import 'theme/lumen_theme.dart';
import 'widgets/reduced_motion.dart';

/// Where someone belongs instead of [location], or null if they may stay.
/// [hasFirstTurns]: a first conversation is in hand, not saved yet.
/// [hasPaid]: a plan is, without one. [recovering]: they came from the link
/// in a "forgot password" email.
String? authRedirect({
  required bool isLoggedIn,
  required String location,
  bool hadAccount = true,
  bool hasLoginNotice = false,
  bool hasFirstTurns = false,
  bool hasPaid = false,
  bool recovering = false,
}) {
  if (isLoggedIn) {
    if (recovering) {
      return location == '/auth/new-password' ? null : '/auth/new-password';
    }
    if (location == '/first/keep') return hasFirstTurns ? null : '/dashboard';
    final before = location.startsWith('/auth') ||
        location.startsWith('/first') ||
        location == '/welcome';
    if (!before) return null;
    return hasFirstTurns ? '/first/keep' : '/dashboard';
  }
  if (location.startsWith('/auth') ||
      location == '/welcome' ||
      location == '/first' ||
      location == '/first/save') {
    return null;
  }
  if (location == '/first/card' || location == '/first/plans') {
    return hasFirstTurns ? null : '/welcome';
  }
  // A waiting notice (a deleted account) is for the login screen.
  if (hasLoginNotice) return '/auth/login';
  if (hasFirstTurns) return '/first/card';
  if (hasPaid) return '/first/save';
  return hadAccount ? '/auth/login' : '/welcome';
}

final List<RouteBase> appRoutes = [
  GoRoute(path: '/welcome', builder: (_, __) => const WelcomeScreen()),
  // The first conversation, before there is an account, and what follows it.
  GoRoute(path: '/first', builder: (_, __) => const FirstConversationScreen()),
  GoRoute(path: '/first/card', builder: (_, __) => const FirstCardScreen()),
  GoRoute(path: '/first/plans', builder: (_, __) => const PaywallScreen()),
  GoRoute(path: '/first/save', builder: (_, __) => const SaveScreen()),
  // The one step after signing in: the conversation is saved.
  GoRoute(path: '/first/keep', builder: (_, __) => const KeepScreen()),
  GoRoute(path: '/auth/login', builder: (_, __) => const LoginScreen()),
  GoRoute(path: '/auth/signup', builder: (_, __) => const SignupScreen()),
  GoRoute(
    path: '/auth/forgot',
    builder: (_, state) => ForgotScreen(email: state.extra as String? ?? ''),
  ),
  GoRoute(
      path: '/auth/new-password',
      builder: (_, __) => const NewPasswordScreen()),
  GoRoute(path: '/dashboard', builder: (_, __) => const DashboardScreen()),
  GoRoute(
    path: '/notebook/:id',
    builder: (_, state) => JournalScreen(
      notebookId: state.pathParameters['id'],
      autoStart: state.uri.queryParameters['start'] == 'true',
      compose: state.uri.queryParameters['compose'] == 'true',
      offTheRecord: state.uri.queryParameters['offrecord'] == 'true',
    ),
  ),
  // A sibling, not a child of /notebook/:id: as a child the JournalScreen
  // stayed mounted beneath the card, rebuilt with the card's URL, and
  // re-entered the notebook it had just left (a new one then started a live
  // session, mic open, behind the card).
  GoRoute(
    path: '/notebook/:id/card',
    builder: (_, state) => ClosingCardScreen(
      notebookId: state.pathParameters['id']!,
    ),
  ),
];

/// The route table; a provider so a test can swap in light screens.
final appRoutesProvider = Provider<List<RouteBase>>((_) => appRoutes);

/// The router is rebuilt only when the signed-in user's id changes, or they
/// begin or finish choosing a new password. Auth
/// also reports token refreshes and metadata updates for the same user (a new
/// Apple account gets one right after sign-in); rebuilding on those threw
/// away every pushed screen. While auth is still loading, the session Supabase
/// restored from disk stands in, so the first redirect already knows.
final routerProvider = Provider<GoRouter>((ref) {
  final routes = ref.watch(appRoutesProvider);
  final restoredId = ref.read(restoredUserIdProvider);
  final userId = ref.watch(authProvider.select(
    (a) => a.isLoading ? restoredId : a.valueOrNull?.id,
  ));
  final recovering = ref.watch(passwordRecoveryProvider);
  final firstRun = ref.read(firstRunProvider);
  return GoRouter(
    initialLocation: userId != null && firstRun.turns.isNotEmpty
        ? '/first/keep'
        : '/dashboard',
    redirect: (context, state) => authRedirect(
      isLoggedIn: userId != null,
      location: state.matchedLocation,
      hadAccount: ref.read(introSeenProvider).hadAccount,
      hasLoginNotice: ref.read(loginNoticeProvider) != null,
      hasFirstTurns: firstRun.turns.isNotEmpty,
      hasPaid: firstRun.paid,
      recovering: recovering,
    ),
    routes: routes,
  );
});

/// The id of the session Supabase restored from disk, or null: none, or
/// Supabase not configured (tests, tools). A provider so tests can inject it.
final restoredUserIdProvider = Provider<String?>((ref) {
  if (Env.supabaseUrl.isEmpty || Env.supabaseAnonKey.isEmpty) return null;
  return accountOf(ref.read(supabaseServiceProvider).currentUser)?.id;
});

/// Remembers that there is an account once auth reports a signed-in user, even
/// one already reported before this provider was first read.
final introSeenMarkerProvider = Provider<void>((ref) {
  void check(User? user) {
    if (user != null) unawaited(ref.read(introSeenProvider).markAccount());
  }

  check(ref.read(authProvider).valueOrNull);
  ref.listen(authProvider, (_, next) => check(next.valueOrNull));
});

class LumenApp extends ConsumerWidget {
  const LumenApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final router = ref.watch(routerProvider);
    // A signed-in person has been through the introduction.
    ref.watch(introSeenMarkerProvider);
    // Locks the keys and clears the notebook key cache on sign-out or when the
    // account changes.
    ref.watch(keyLifecycleProvider);
    return MaterialApp.router(
      title: 'Lumen',
      debugShowCheckedModeBanner: false,
      theme: LumenTheme.light(),
      routerConfig: router,
      builder: (context, child) => ReducedMotion(
        child: AppLockGate(
          child: VoiceServicesScope(child: child ?? const SizedBox.shrink()),
        ),
      ),
    );
  }
}
