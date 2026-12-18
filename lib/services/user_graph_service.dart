import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../logic/cross_session_memory.dart';
import '../providers/supabase_provider.dart';

final userGraphServiceProvider = Provider<UserGraphService>(
  (ref) => UserGraphService(ref.watch(supabaseClientProvider)),
);

/// LM-130: reads the user's merged graph across every notebook
/// (`get_user_graph`) so extraction can reuse people and things from earlier
/// sessions. Fail-open: any failure answers null and the app behaves as if
/// there were no earlier sessions.
class UserGraphService {
  final Future<dynamic> Function() _call;
  final Duration _timeout;

  UserGraphService(SupabaseClient client,
      {Duration timeout = const Duration(seconds: 5)})
      : _call = (() async => await client.rpc('get_user_graph')),
        _timeout = timeout;

  /// For tests only: [call] stands in for the RPC.
  UserGraphService.withInvoker(this._call,
      {Duration timeout = const Duration(seconds: 5)})
      : _timeout = timeout;

  Future<EarlierMemory?> load() async {
    try {
      return EarlierMemory.fromJson(await _call().timeout(_timeout));
    } catch (_) {
      return null;
    }
  }
}
