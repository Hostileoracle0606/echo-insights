import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../logic/cross_session_memory.dart';
import '../models/entity.dart';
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
/// Only a success is kept. One deadline ([loadTimeout]) covers the read and
/// the name-map [sync]; a failure or a timeout backs off for [retryAfter] and
/// is then retried on a later call. A load that finishes after the notebook
/// changed or after [clear] is dropped before anything is synced or kept.
class EarlierMemoryCache {
  EarlierMemoryCache(
    this._load, {
    this.sync,
    DateTime Function()? now,
    this.retryAfter = const Duration(seconds: 15),
    this.loadTimeout = const Duration(seconds: 8),
  }) : _now = now ?? DateTime.now;

  final Future<EarlierMemory?> Function() _load;

  /// Puts the entities' names into the on-device name map before any request
  /// can carry them. A failure is a failed load.
  final Future<void> Function(Iterable<Entity> entities)? sync;
  final DateTime Function() _now;
  final Duration retryAfter;
  final Duration loadTimeout;

  String? _notebookId;
  EarlierMemory? _memory;
  Future<EarlierMemory?>? _loading;
  DateTime? _retryAt;
  int _epoch = 0;
  int _attempt = 0;
  int _waitedAttempt = -1;

  /// What is held for [notebookId], without loading.
  EarlierMemory? peek(String notebookId) =>
      _notebookId == notebookId ? _memory : null;

  /// Starts a load unless one is held, in flight, or backing off; answers the
  /// memory (null when there is none). [blocked] (ids) and [exclude] (a test
  /// on the row, e.g. the forgotten list's names) are read when a load lands:
  /// anyone forgotten or removed meanwhile is left out and never synced.
  Future<EarlierMemory?> start(
    String notebookId, {
    Set<String> Function()? blocked,
    bool Function(Entity entity)? exclude,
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
    _attempt++;
    Set<String> blockedNow(EarlierMemory memory) => {
          ...?blocked?.call(),
          if (exclude != null)
            for (final e in memory.entities.values)
              if (exclude(e)) e.id,
        };
    Future<EarlierMemory?> work() async {
      final loaded = await _load();
      if (loaded == null || epoch != _epoch) return null;
      final usable = loaded.without(blockedNow(loaded));
      await sync?.call(usable.entities.values);
      return epoch == _epoch ? usable : null;
    }

    return _loading = work().timeout(loadTimeout).then<EarlierMemory?>(
      (loaded) {
        if (epoch != _epoch) return null;
        _loading = null;
        if (loaded == null) {
          _retryAt = _now().add(retryAfter);
          return null;
        }
        _retryAt = null;
        return _memory = loaded.without(blockedNow(loaded));
      },
      onError: (Object _) {
        if (epoch != _epoch) return null;
        _loading = null;
        _retryAt = _now().add(retryAfter);
        return null;
      },
    );
  }

  /// For an extraction turn: what is held, else a load in flight waited for
  /// at most [wait] and only once per load attempt (a later turn just uses
  /// whatever has landed), else a new attempt after a back-off.
  Future<EarlierMemory?> forTurn(
    String notebookId, {
    Set<String> Function()? blocked,
    bool Function(Entity entity)? exclude,
    Duration wait = const Duration(milliseconds: 1500),
  }) async {
    final started = start(notebookId, blocked: blocked, exclude: exclude);
    if (_loading == null) return started;
    if (_waitedAttempt == _attempt) return peek(notebookId);
    _waitedAttempt = _attempt;
    return started.timeout(wait, onTimeout: () => null);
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
  return EarlierMemoryCache(
    () => ref.read(userGraphServiceProvider).load(),
    // Their names go into the name map once, before any request carries them.
    sync: (entities) => ref.read(pseudonymServiceProvider).syncGraph(entities),
  );
});
