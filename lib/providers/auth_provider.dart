import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../env.dart';
import 'supabase_provider.dart';

/// The signed-in user, or null. Someone in their first conversation has an
/// anonymous Supabase user before they have an account (first_run.dart): to
/// the app that is signed out.
User? accountOf(User? user) => user == null || user.isAnonymous ? null : user;

final authProvider = StreamProvider<User?>((ref) {
  if (Env.supabaseUrl.isEmpty || Env.supabaseAnonKey.isEmpty) {
    return Stream<User?>.value(null);
  }
  final client = ref.watch(supabaseClientProvider);
  return client.auth.onAuthStateChange
      .map((event) => accountOf(event.session?.user));
});

/// The signed-in user's first name for greetings, or '' when there's no good
/// name to show (so callers can fall back to an un-personalized greeting).
final displayNameProvider = Provider<String>((ref) {
  return _firstName(ref.watch(authProvider).valueOrNull);
});

String _firstName(User? user) {
  final meta = user?.userMetadata;
  for (final key in const ['name', 'full_name', 'display_name']) {
    final value = meta?[key];
    if (value is String && value.trim().isNotEmpty) {
      return value.trim().split(' ').first;
    }
  }
  final email = user?.email;
  // A hidden Apple email is a random string, not a name to greet.
  if (email != null &&
      email.contains('@') &&
      !email.toLowerCase().endsWith('@privaterelay.appleid.com')) {
    final handle = email.split('@').first.split(RegExp(r'[._+-]')).first;
    if (handle.isNotEmpty && handle.length <= 14) {
      return handle[0].toUpperCase() + handle.substring(1);
    }
  }
  return '';
}
