import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lumen/providers/auth_provider.dart';
import 'package:lumen/providers/key_setup_provider.dart';
import 'package:lumen/services/key_setup_service.dart' show KeyStatus;
import 'package:supabase_flutter/supabase_flutter.dart' show User;

/// Someone signed in, with this account's keys on the phone: what a
/// conversation needs before the microphone.
final signedInWithKeys = <Override>[
  authProvider.overrideWith((ref) => Stream.value(const User(
        id: 'user-1',
        appMetadata: {},
        userMetadata: {},
        aud: 'authenticated',
        createdAt: '2026-12-18T00:00:00Z',
      ))),
  keyStatusProvider.overrideWith(_KeysReady.new),
];

class _KeysReady extends KeyStatusNotifier {
  @override
  Future<KeyStatus> build() async => KeyStatus.ready;
}
