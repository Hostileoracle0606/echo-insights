import 'dart:convert';
import '../crypto/lumen_crypto.dart';
import 'card_brief_sealing.dart' show byteaFromJson, byteaLiteral;
import 'notebook_key_directory.dart' show KeyRpc;

/// Whether old plaintext conversation rows remain: none, some, or not known
/// (offline, or the check failed). Unknown is never read as either answer.
enum OldRows { none, some, unknown }

/// Where this account stands before a conversation may start (MVP).
enum KeyStatus {
  /// This phone holds the account's keys and the server has flagged the
  /// account encrypted. Conversations may start.
  ready,

  /// No keys on this phone and none on the server: make them, show the phrase.
  needsSetup,

  /// The server has a key bundle this phone cannot open: type the phrase
  /// (a new or replacement phone, a reinstall). LM-89: the phrase is the only
  /// way a new phone gets the key.
  needsRestore,
}

/// Reads the signed-in user's `key_bundles` row (owner-only RLS): columns
/// `wrapped_master`, `kdf`, `mk_version`, `check_ct`, `encrypted_at`. Null
/// when the account has none.
typedef BundleRowReader = Future<Map<String, dynamic>?> Function();

/// First-run key setup and the check that gates the first conversation.
/// No widgets here (the screens live in lib/crypto_ui). Nothing here sees key
/// bytes: the [KeyManager] holds them.
class KeySetupService {
  KeySetupService({
    required KeyManager keys,
    required KeyRpc rpc,
    required BundleRowReader readBundle,
    required String? Function() userId,
  })  : _keys = keys,
        _rpc = rpc,
        _readBundle = readBundle,
        _userId = userId;

  final KeyManager _keys;
  final KeyRpc _rpc;
  final BundleRowReader _readBundle;
  final String? Function() _userId;

  String _user() {
    final user = _userId();
    if (user == null) throw StateError('A signed-in session is required');
    return user;
  }

  /// What to do next. May throw [KeyManagementException] with
  /// [KeyFailure.deviceLocked] before the first unlock since restart (wait and
  /// ask again); never makes or changes a key.
  Future<KeyStatus> status() async {
    final user = _user();
    final row = await _readBundle();
    var unlocked = false;
    try {
      unlocked = await _keys.unlock(user);
    } on KeyManagementException catch (e) {
      // The phone's wrapping key is gone (erased or restored phone): the
      // blob here is useless, the phrase is the way back. A phone that has
      // only not been unlocked since restart (deviceLocked) is different: that
      // is wait-and-retry, so it is rethrown.
      if (e.failure != KeyFailure.deviceKeyLost) rethrow;
    }
    if (row == null) return KeyStatus.needsSetup;
    if (!unlocked) return KeyStatus.needsRestore;
    final bundle = _bundleFromRow(row);
    if (!await _keys.bundleMatchesDevice(bundle)) return KeyStatus.needsRestore;
    if (row['encrypted_at'] == null) {
      // The phone and the bundle agree but an earlier setup stopped before the
      // flag: finish it rather than asking for a new phrase.
      await _enable();
    }
    return KeyStatus.ready;
  }

  /// Uploads the new account's bundle and suppression key, then flags the
  /// account encrypted. The flag goes last, so a failure part-way never leaves
  /// an account that refuses plaintext without keys behind it.
  Future<void> upload(AccountKeys account) async {
    final bundle = account.bundle;
    final saved = await _rpc('put_key_bundle', {
      'p_wrapped_master': byteaLiteral(bundle.wrappedMaster),
      'p_kdf': kdfToJson(bundle.kdf),
      'p_mk_version': bundle.mkVersion,
      'p_check_ct': byteaLiteral(bundle.checkCiphertext),
    });
    if (saved is! Map || saved['status'] != 'saved') {
      throw const FormatException('Invalid put_key_bundle response');
    }
    final suppression = account.suppressionKey;
    final key = await _rpc('put_wrapped_key', {
      'p_key_id': suppression.keyId.toString(),
      'p_purpose': 'suppression',
      'p_notebook_id': null,
      'p_wrapped': byteaLiteral(suppression.wrapped),
      'p_mk_version': suppression.mkVersion,
    });
    if (key is! Map || key['status'] != 'saved') {
      throw const FormatException('Invalid put_wrapped_key response');
    }
    await _enable();
  }

  Future<void> _enable() async {
    final result = await _rpc('enable_account_encryption');
    if (result is! Map || result['status'] != 'encrypted') {
      throw const FormatException('Invalid enable_account_encryption response');
    }
  }

  /// How many conversation rows are still stored in the clear, by table
  /// (`conversation_plaintext_counts`: counts only, changes nothing).
  Future<Map<String, int>> plaintextCounts() async {
    final data = await _rpc('conversation_plaintext_counts');
    if (data is! Map) {
      throw const FormatException('Invalid conversation_plaintext_counts');
    }
    return {
      for (final e in data.entries) '${e.key}': (e.value as num).toInt(),
    };
  }

  /// Whether the privacy claim "your conversations are encrypted" is true for
  /// this account right now: this phone holds the keys, the account is flagged
  /// encrypted, and no conversation row is left in the clear. Anything unknown
  /// (offline, locked phone) is false: the claim is never shown on a guess.
  ///
  /// Accounts that wrote conversations before the MVP have old plaintext rows
  /// and stay false until those are deleted (see docs/security/admin-access.md,
  /// "Accounts from before the MVP"); LM-106 (in-place migration) is not built.
  Future<bool> conversationsEncrypted() async {
    try {
      if (await status() != KeyStatus.ready) return false;
      final counts = await plaintextCounts();
      return counts.values.every((n) => n == 0);
    } catch (_) {
      return false;
    }
  }

  /// Old plaintext rows, three ways: [OldRows.none] when counts are all zero,
  /// [OldRows.some] when any is not, [OldRows.unknown] when the keys are not
  /// ready here or the check could not be made.
  Future<OldRows> oldRows() async {
    try {
      if (await status() != KeyStatus.ready) return OldRows.unknown;
      final counts = await plaintextCounts();
      return counts.values.every((n) => n == 0) ? OldRows.none : OldRows.some;
    } catch (_) {
      return OldRows.unknown;
    }
  }

  /// The account's key bundle, for the phrase entry screen; null when none.
  Future<KeyBundle?> fetchBundle() async {
    final row = await _readBundle();
    return row == null ? null : _bundleFromRow(row);
  }

  static KeyBundle _bundleFromRow(Map<String, dynamic> row) {
    final wrapped = byteaFromJson(row['wrapped_master']);
    final check = byteaFromJson(row['check_ct']);
    final kdf = row['kdf'];
    if (wrapped == null || check == null || kdf is! Map) {
      throw const FormatException('Invalid key bundle');
    }
    return KeyBundle(
      wrappedMaster: wrapped,
      kdf: kdfFromJson(kdf.cast<String, dynamic>()),
      mkVersion: (row['mk_version'] as num).toInt(),
      checkCiphertext: check,
    );
  }
}

Map<String, dynamic> kdfToJson(KdfParams k) => {
      'algorithm': k.algorithm,
      'version': k.version,
      'memoryKiB': k.memoryKiB,
      'iterations': k.iterations,
      'parallelism': k.parallelism,
      'salt': base64Encode(k.salt),
    };

KdfParams kdfFromJson(Map<String, dynamic> j) => KdfParams(
      algorithm: j['algorithm'] as String,
      version: (j['version'] as num).toInt(),
      memoryKiB: (j['memoryKiB'] as num).toInt(),
      iterations: (j['iterations'] as num).toInt(),
      parallelism: (j['parallelism'] as num).toInt(),
      salt: base64Decode(j['salt'] as String),
    );
