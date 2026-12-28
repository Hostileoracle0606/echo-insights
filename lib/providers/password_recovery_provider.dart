import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../env.dart';
import 'login_notice_provider.dart';
import 'supabase_provider.dart';

/// Shown on login when a link from an email could not be used.
const linkFailedNotice =
    "That link didn't work. Please ask for a new one, and open it on this "
    'phone.';

/// True from opening the link in a "forgot password" email, which signs the
/// person in, until they have chosen a new password or put it off.
class PasswordRecovery extends Notifier<bool> {
  @override
  bool build() {
    if (Env.supabaseUrl.isEmpty || Env.supabaseAnonKey.isEmpty) return false;
    final sub = ref.read(supabaseClientProvider).auth.onAuthStateChange.listen(
      (event) {
        if (event.event == AuthChangeEvent.passwordRecovery) state = true;
        if (event.session == null) state = false;
      },
      onError: (Object error) {
        if (isFailedLink(error)) {
          ref.read(loginNoticeProvider.notifier).show(linkFailedNotice);
        }
      },
    );
    ref.onDispose(() => unawaited(sub.cancel()));
    return false;
  }

  void done() => state = false;
}

/// A link that is used up or too old, or that was asked for on another phone.
bool isFailedLink(Object error) =>
    error is AuthException &&
    (error.statusCode == 'otp_expired' ||
        error.message.startsWith('Code verifier'));

final passwordRecoveryProvider =
    NotifierProvider<PasswordRecovery, bool>(PasswordRecovery.new);
