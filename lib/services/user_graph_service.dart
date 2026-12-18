import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../logic/cross_session_memory.dart';
import '../providers/pseudonym_provider.dart';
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

/// LM-130: the earlier memory for the open notebook, loaded once per session.
///
/// Only a success is kept. After a failure the next call backs off for
/// [retryAfter] and then tries again, so a bad connection at session start
/// does not cost the whole session. A load that finishes after the notebook
/// changed (or after [clear]) is dropped, never assigned.
class EarlierMemoryCache {
  EarlierMemoryCache(
    this._load, {
    DateTime Function()? now,
    this.retryAfter = const Duration(seconds: 15),
  }) : _now = now ?? DateTime.now;

  final Future<EarlierMemory?> Function() _load;
  final DateTime Function() _now;
  final Duration retryAfter;

  String? _notebookId;
  EarlierMemory? _memory;
  Future<EarlierMemory?>? _loading;
  DateTime? _retryAt;
  int _epoch = 0;

  /// What is held for [notebookId], without loading.
  EarlierMemory? peek(String notebookId) =>
      _notebookId == notebookId ? _memory : null;

  /// Starts a load unless one is held, in flight, or backing off; answers the
  /// memory (null when there is none). [blocked] is read when a load lands:
  /// anyone forgotten or removed meanwhile is left out.
  Future<EarlierMemory?> start(
    String notebookId, {
    Set<String> Function()? blocked,
  }) {
    if (_notebookId != notebookId) {
      _epoch++;
      _notebookId = notebookId;
      _memory = null;
      _loading = null;
      _retryAt = null;
    }
    final held = _memory;
    if (held != null) return Future.value(held);
    final inFlight = _loading;
    if (inFlight != null) return inFlight;
    final retry = _retryAt;
    if (retry != null && _now().isBefore(retry)) return Future.value(null);
    final epoch = _epoch;
    return _loading = () async {
      EarlierMemory? loaded;
      try {
        loaded = await _load();
      } catch (_) {
        loaded = null;
      }
      if (epoch != _epoch) return null;
      _loading = null;
      if (loaded == null) {
        _retryAt = _now().add(retryAfter);
        return null;
      }
      _retryAt = null;
      return _memory = loaded.without(blocked?.call() ?? const {});
    }();
  }

  /// Forgotten or removed: gone from what is held.
  void drop(Set<String> ids) => _memory = _memory?.without(ids);

  /// Session over or signed out: nothing is kept.
  void clear() {
    _epoch++;
    _notebookId = null;
    _memory = null;
    _loading = null;
    _retryAt = null;
  }
}

final earlierMemoryCacheProvider = Provider<EarlierMemoryCache>((ref) {
  return EarlierMemoryCache(() async {
    final memory = await ref.read(userGraphServiceProvider).load();
    if (memory == null) return null;
    // Their names go into the name map once, before any request carries them
    // (a failure here is a failed load: nothing earlier is used).
    await ref.read(pseudonymServiceProvider).syncGraph(memory.entities.values);
    return memory;
  });
});
