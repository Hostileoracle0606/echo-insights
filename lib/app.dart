import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show User;

import 'env.dart';
import 'providers/auth_provider.dart';
import 'providers/key_setup_provider.dart';
import 'providers/login_notice_provider.dart';
import 'providers/supabase_provider.dart';
import 'providers/voice_services_provider.dart';
import 'screens/auth/login_screen.dart';
import 'screens/auth/signup_screen.dart';
import 'screens/auth/start_screen.dart';
import 'screens/card/closing_card_screen.dart';
import 'screens/dashboard/dashboard_screen.dart';
import 'screens/journal/journal_screen.dart';
import 'screens/welcome/welcome_screen.dart';
import 'security/app_lock_gate.dart';
import 'services/intro_seen_store.dart';
import 'theme/lumen_theme.dart';
import 'widgets/reduced_motion.dart';

String? authRedirect({
  required bool isLoggedIn,
  required String location,
  bool introSeen = true,
  bool hasLoginNotice = false,
}) {
  final isAuthRoute = location.startsWith('/auth');
  final isWelcome = location == '/welcome';
  if (isLoggedIn) return isAuthRoute || isWelcome ? '/dashboard' : null;
  if (isAuthRoute || isWelcome) return null;
  // A waiting notice (a deleted account) is for the login screen.
  return introSeen || hasLoginNotice ? '/auth/login' : '/welcome';
}

final List<RouteBase> appRoutes = [
  // Both carry the story picked in the introduction, so that Back from the
  // account screen returns to it.
  GoRoute(
    path: '/welcome',
    builder: (_, state) => WelcomeScreen(backToStory: state.extra as int?),
  ),
  GoRoute(
    path: '/auth/start',
    builder: (_, state) => StartScreen(story: state.extra as int?),
  ),
  GoRoute(path: '/auth/login', builder: (_, __) => const LoginScreen()),
  GoRoute(path: '/auth/signup', builder: (_, __) => const SignupScreen()),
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

/// The router is rebuilt only when the signed-in user's id changes. Auth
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
  return GoRouter(
    initialLocation: '/dashboard',
    redirect: (context, state) => authRedirect(
      isLoggedIn: userId != null,
      location: state.matchedLocation,
      introSeen: ref.read(introSeenProvider).value,
      hasLoginNotice: ref.read(loginNoticeProvider) != null,
    ),
    routes: routes,
  );
});

/// The id of the session Supabase restored from disk, or null: none, or
/// Supabase not configured (tests, tools). A provider so tests can inject it.
final restoredUserIdProvider = Provider<String?>((ref) {
  if (Env.supabaseUrl.isEmpty || Env.supabaseAnonKey.isEmpty) return null;
  return ref.read(supabaseServiceProvider).currentUser?.id;
});

/// Marks the introduction seen once auth reports a signed-in user, including
/// one already reported before this provider was first read.
final introSeenMarkerProvider = Provider<void>((ref) {
  void check(User? user) {
    if (user != null) unawaited(ref.read(introSeenProvider).mark());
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
