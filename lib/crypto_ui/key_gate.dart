import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers/auth_provider.dart';
import '../providers/key_manager_provider.dart';
import '../providers/key_setup_provider.dart';
import '../services/key_setup_service.dart';
import 'recovery_entry_controller.dart';
import 'recovery_entry_screen.dart';
import 'recovery_setup_controller.dart';
import 'recovery_setup_screen.dart';

/// Blocks a conversation until this phone holds the account's keys and the
/// account is flagged encrypted (MVP). True to go on.
///
/// - No keys anywhere: the LM-91 setup flow (explanation, the 12 words shown
///   once, a confirmation), then the bundle is uploaded and the account
///   flagged.
/// - A bundle on the server this phone cannot open (new phone, reinstall): the
///   phrase entry screen. LM-89: the phrase is how a new phone gets the key.
/// - Anything unknown (offline, phone still locked): false, so nothing is
///   recorded without a key. The caller says "try again".
Future<bool> ensureKeysReady(BuildContext context, WidgetRef ref) async {
  final KeyStatus status;
  try {
    status = await ref.read(keyStatusProvider.future);
  } catch (_) {
    return false;
  }
  if (status == KeyStatus.ready) return true;
  if (!context.mounted) return false;
  final user = ref.read(authProvider).valueOrNull;
  if (user == null) return false;
  final service = ref.read(keySetupServiceProvider);
  final keys = ref.read(keyManagerProvider);
  final bool done;
  if (status == KeyStatus.needsSetup) {
    final controller = RecoverySetupController(
      keyManager: keys,
      userId: user.id,
      onComplete: service.upload,
    );
    done = await Navigator.of(context).push<bool>(MaterialPageRoute(
          fullscreenDialog: true,
          builder: (_) => RecoverySetupScreen(controller: controller),
        )) ??
        false;
    controller.dispose();
  } else {
    final controller = RecoveryEntryController(
      keyManager: keys,
      userId: user.id,
      fetchBundle: service.fetchBundle,
    );
    done = await Navigator.of(context).push<bool>(MaterialPageRoute(
          fullscreenDialog: true,
          builder: (_) => RecoveryEntryScreen(controller: controller),
        )) ??
        false;
    controller.dispose();
  }
  if (!done) return false;
  return await ref.read(keyStatusProvider.notifier).refresh() ==
      KeyStatus.ready;
}
