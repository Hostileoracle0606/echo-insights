import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'app.dart';
import 'env.dart';
import 'first_run/first_run.dart';
import 'first_run/first_run_store.dart';
import 'providers/deletion_resume.dart';
import 'logic/timing_marks.dart';
import 'security/fresh_install.dart';
import 'services/intro_seen_store.dart';
import 'services/markdown_export.dart';
import 'services/shared_log.dart';

Future<void> main() async {
  // The one clock every timing mark reads; silent unless LUMEN_TIMING=1.
  TimingMarks.instance
    ..start()
    ..mark('process_start');
  WidgetsFlutterBinding.ensureInitialized();
  await Env.load();

  // A reinstall must not inherit the last install's real names (R31): the
  // Keychain outlives the app, so it is wiped on the first launch.
  await wipeKeychainOnFreshInstall(
    flag: NativeInstallFlag(),
    delete: deleteKeychainItem,
  );

  if (Env.supabaseUrl.isNotEmpty && Env.supabaseAnonKey.isNotEmpty) {
    await Supabase.initialize(
      url: Env.supabaseUrl,
      publishableKey: Env.supabaseAnonKey,
    );
  }

  // Journal exports left in the temporary directory by earlier runs.
  unawaited(sweepStaleExports());
  // Entries in "What Lumen shared" older than 7 days (LM-57).
  unawaited(SharedLog.instance.sweep().catchError((Object _) {}));

  // The app's providers, shared with the launch work below.
  final introSeen = await IntroSeen.load(FileIntroSeenStore());
  const firstRuns = KeychainFirstRunStore();
  final waiting = await firstRuns.read().catchError((Object _) => null);
  final container = ProviderContainer(overrides: [
    introSeenProvider.overrideWithValue(introSeen),
    firstRunStoreProvider.overrideWithValue(firstRuns),
    savedFirstRunProvider.overrideWithValue(waiting),
  ]);
  // A deletion whose "queued" answer never arrived is resent; the phone is
  // wiped only once the server answers (or the session is already gone).
  if (Env.supabaseUrl.isNotEmpty && Env.supabaseAnonKey.isNotEmpty) {
    unawaited(resumePendingDeletion(container));
  }

  runApp(UncontrolledProviderScope(
    container: container,
    child: const LumenApp(),
  ));
  WidgetsBinding.instance
      .addPostFrameCallback((_) => TimingMarks.instance.mark('first_frame'));
}
