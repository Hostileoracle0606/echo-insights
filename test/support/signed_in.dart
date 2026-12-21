import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lumen/providers/auth_provider.dart';
import 'package:lumen/providers/key_setup_provider.dart';
import 'package:lumen/security/app_lock_provider.dart';
import 'package:lumen/services/key_setup_service.dart' show KeyStatus;
import 'package:supabase_flutter/supabase_flutter.dart' show User;

import '../app_lock_test.dart' show MemoryStore;

/// Someone signed in, with this account's keys on the phone and no app lock:
/// what a conversation needs before the microphone.
final signedInWithKeys = <Override>[
  authProvider.overrideWith((ref) => Stream.value(const User(
        id: 'user-1',
        appMetadata: {},
        userMetadata: {},
        aud: 'authenticated',
        createdAt: '2026-12-18T00:00:00Z',
      ))),
  keyStatusProvider.overrideWith(_KeysReady.new),
  privacyPreferenceStoreProvider.overrideWithValue(MemoryStore()),
];

class _KeysReady extends KeyStatusNotifier {
  @override
  Future<KeyStatus> build() async => KeyStatus.ready;
}
