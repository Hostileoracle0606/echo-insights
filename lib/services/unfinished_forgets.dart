import 'dart:async';
import 'dart:convert';

import 'forget_drops.dart' show ForgetPendingException;
import 'pseudonym_store.dart';

/// A Forget that has started and is not known to have finished: the person's
/// id and the names they went by. Kept in the Keychain beside the forgotten
/// list (the names are needed to rewrite sealed rows, and are never written to
/// an ordinary file).
class UnfinishedForget {
  const UnfinishedForget({required this.entityId, required this.names});

  final String entityId;
  final List<String> names;

  Map<String, dynamic> toJson() => {'entityId': entityId, 'names': names};

  factory UnfinishedForget.fromJson(Map<String, dynamic> json) =>
      UnfinishedForget(
        entityId: json['entityId'] as String,
        names: (json['names'] as List).cast<String>(),
      );
}

/// The durable list of Forgets still to finish, per signed-in account. Written
/// BEFORE a Forget does anything, and removed only when it has finished, so an
/// app kill, a timeout, being offline or a refused call can never leave a
/// Forget half done and forgotten about.
class UnfinishedForgetStore {
  UnfinishedForgetStore(this._store, {required String? Function() userId})
      : _userId = userId;

  final PseudonymStore _store;
  final String? Function() _userId;

  /// {userId: [forget, ...]}
  Future<Map<String, List<UnfinishedForget>>> _all() async {
    final raw = await _store.read();
    if (raw == null) return {};
    // A disk that cannot be read is an error, not "nothing to finish".
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    return {
      for (final e in decoded.entries)
        e.key: [
          for (final f in e.value as List)
            UnfinishedForget.fromJson((f as Map).cast<String, dynamic>()),
        ],
    };
  }

  Future<void> _save(Map<String, List<UnfinishedForget>> all) async {
    all.removeWhere((_, v) => v.isEmpty);
    if (all.isEmpty) return _store.delete();
    return _store.write(jsonEncode({
      for (final e in all.entries) e.key: [for (final f in e.value) f.toJson()],
    }));
  }

  String _user() {
    final user = _userId();
    if (user == null) throw StateError('A signed-in session is required');
    return user;
  }

  Future<List<UnfinishedForget>> list() async =>
      List.of((await _all())[_user()] ?? const []);

  Future<void> add(UnfinishedForget forget) async {
    final user = _user();
    final all = await _all();
    final mine = all[user] ?? [];
    mine.removeWhere((f) => f.entityId == forget.entityId);
    mine.add(forget);
    all[user] = mine;
    await _save(all);
  }

  /// Account deletion: the whole item goes (every account's markers on this
  /// phone, like the turn journal: the phone is wiped).
  Future<void> clearAll() => _store.delete();

  Future<void> remove(String entityId) async {
    final user = _user();
    final all = await _all();
    all[user]?.removeWhere((f) => f.entityId == entityId);
    await _save(all);
  }
}

Future<int>? _running;

/// Runs every unfinished Forget through [finish] (which does the sealed
/// rewrite and the server forget, as the Forget screen does) and clears each
/// marker that succeeds. One that is still pending (offline), or fails, keeps
/// its marker, and the next one is still tried. One run at a time. Returns how
/// many finished.
///
/// Called at app start, on coming back to the app, and whenever a send is
/// answered (a sign the connection is back), until the list is empty.
Future<int> runUnfinishedForgets(
  UnfinishedForgetStore store,
  Future<void> Function(UnfinishedForget forget) finish,
) {
  final running = _running;
  if (running != null) return running;
  final run = _runAll(store, finish).whenComplete(() => _running = null);
  _running = run;
  return run;
}

Future<int> _runAll(
  UnfinishedForgetStore store,
  Future<void> Function(UnfinishedForget forget) finish,
) async {
  var done = 0;
  final List<UnfinishedForget> todo;
  try {
    todo = await store.list();
  } catch (_) {
    return 0;
  }
  for (final forget in todo) {
    try {
      await finish(forget);
    } on ForgetPendingException {
      continue; // still offline: the marker stays
    } catch (_) {
      continue; // refused or failed: the marker stays, the next is tried
    }
    try {
      await store.remove(forget.entityId);
      done += 1;
    } catch (_) {
      // Cleared next time; finishing again is safe.
    }
  }
  return done;
}
