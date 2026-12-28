import 'package:supabase_flutter/supabase_flutter.dart';

/// What to tell the person when an email sign-in or sign-up fails. The server's
/// own words for a refusal ("Invalid login credentials") are written to be
/// read; anything else is not, and can carry an address or a token.
String authErrorMessage(Object error, String fallback) => switch (error) {
      // Its message is the network library's own, address and all.
      AuthRetryableFetchException() =>
        "Couldn't reach Lumen. Check your connection and try again.",
      AuthUnknownException() => fallback,
      AuthException(:final message) => message,
      _ => fallback,
    };
