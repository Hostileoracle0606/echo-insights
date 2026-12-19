import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../crypto/lumen_crypto.dart';
import 'key_errors.dart';

/// LM-93: the closing card and the session brief are sealed on the phone with
/// the key module and saved as ciphertext (`save_session_card_enc`,
/// `save_session_brief_enc`). The runtime never sees a key and writes nothing.
///
/// What each ciphertext is bound to (spec 2.4, [RecordContext]):
///
/// | Payload | key | table | row id | field set | notebook |
/// |---|---|---|---|---|---|
/// | the card | the notebook's key | `session_cards` | notebook id | `card` | the notebook |
/// | the brief | the user-data key | `session_briefs` | user id | `brief` | none (all zero) |
/// | the brief's audio | the user-data key | `session_briefs` | user id | `brief_audio` | none |
const cardTable = 'session_cards';
const briefTable = 'session_briefs';
const cardFieldSet = 'card';
const briefFieldSet = 'brief';
const briefAudioFieldSet = 'brief_audio';

/// A PostgREST `bytea` value for an RPC argument or column: `\x` and hex.
String byteaLiteral(List<int> bytes) {
  final out = StringBuffer(r'\x');
  for (final b in bytes) {
    out.write(b.toRadixString(16).padLeft(2, '0'));
  }
  return out.toString();
}

/// Bytes from what PostgREST returns for a `bytea` column (`\x` and hex), or
/// null for a null or unreadable value.
Uint8List? byteaFromJson(Object? value) {
  if (value is! String || !value.startsWith(r'\x')) return null;
  final hex = value.substring(2);
  if (hex.length.isOdd) return null;
  final out = Uint8List(hex.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    final byte = int.tryParse(hex.substring(i * 2, i * 2 + 2), radix: 16);
    if (byte == null) return null;
    out[i] = byte;
  }
  return out;
}

/// What the device sealed for one save: ciphertext only, safe to keep on disk.
/// Kept until the save is answered, so a retry sends the same bytes (LM-93,
/// spec 9: a retry replays identical ciphertext, never a fresh encryption
/// with a new nonce).
class SealedRecord {
  SealedRecord({
    required this.revision,
    required this.keyId,
    required this.payload,
    this.audio,
    this.sampleRate,
  });

  /// The notebook revision the content is for.
  final int revision;
  final KeyId keyId;

  /// The envelope for the card or the brief.
  final Uint8List payload;

  /// The brief's audio envelope; null for a brief with no audio.
  final Uint8List? audio;
  final int? sampleRate;

  Map<String, dynamic> toJson() => {
        'revision': revision,
        'keyId': keyId.toString(),
        'payload': base64Encode(payload),
        if (audio != null) 'audio': base64Encode(audio!),
        if (sampleRate != null) 'sampleRate': sampleRate,
      };

  static SealedRecord? fromJson(Object? json) {
    if (json is! Map) return null;
    final revision = json['revision'];
    final keyId = json['keyId'];
    final payload = json['payload'];
    if (revision is! int || keyId is! String || payload is! String) {
      return null;
    }
    try {
      final audio = json['audio'];
      final rate = json['sampleRate'];
      return SealedRecord(
        revision: revision,
        keyId: KeyId.parse(keyId),
        payload: base64Decode(payload),
        audio: audio is String ? base64Decode(audio) : null,
        sampleRate: rate is int ? rate : null,
      );
    } on FormatException {
      return null;
    } on ArgumentError {
      return null;
    }
  }
}

/// Where sealed records wait for their save to be answered. Holds ciphertext
/// only (no key, no text).
abstract interface class PendingSealedStore {
  Future<SealedRecord?> read(String id);
  Future<void> write(String id, SealedRecord record);
  Future<void> delete(String id);
}

class InMemoryPendingSealedStore implements PendingSealedStore {
  final records = <String, SealedRecord>{};

  @override
  Future<SealedRecord?> read(String id) async => records[id];

  @override
  Future<void> write(String id, SealedRecord record) async {
    records[id] = record;
  }

  @override
  Future<void> delete(String id) async {
    records.remove(id);
  }
}

/// One small file per pending record under the app's support directory
/// (private to the app, not synced). It holds ciphertext and key ids only.
class FilePendingSealedStore implements PendingSealedStore {
  FilePendingSealedStore({Future<Directory> Function()? directoryProvider})
      : _directoryProvider =
            directoryProvider ?? getApplicationSupportDirectory;

  final Future<Directory> Function() _directoryProvider;

  Future<File> _file(String id) async {
    final root = await _directoryProvider();
    // The id is built from uuids and fixed words; keep it a plain file name.
    final safe = id.replaceAll(RegExp(r'[^A-Za-z0-9_.-]'), '_');
    return File('${root.path}/pending_sealed/$safe.json');
  }

  @override
  Future<SealedRecord?> read(String id) async {
    try {
      final file = await _file(id);
      if (!await file.exists()) return null;
      return SealedRecord.fromJson(jsonDecode(await file.readAsString()));
    } catch (error) {
      debugPrint('pending sealed record unreadable (${error.runtimeType})');
      return null;
    }
  }

  @override
  Future<void> write(String id, SealedRecord record) async {
    final file = await _file(id);
    await file.parent.create(recursive: true);
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(jsonEncode(record.toJson()), flush: true);
    await tmp.rename(file.path);
  }

  @override
  Future<void> delete(String id) async {
    try {
      final file = await _file(id);
      if (await file.exists()) await file.delete();
    } catch (error) {
      debugPrint('pending sealed record not removed (${error.runtimeType})');
    }
  }
}

/// A brief as opened: its text and (when it had any) its audio.
class OpenedBrief {
  OpenedBrief({required this.brief, required this.audio});
  final Map<String, dynamic> brief;
  final Uint8List? audio;
}

/// Seals and opens the card and the brief with the [KeyManager].
///
/// [notebookKey] answers which key seals a notebook's card (the key
/// directory's job: fetch the notebook's wrapped key or create and register
/// one, then load it into the manager). [userId] is the signed-in user.
class CardBriefSealer {
  CardBriefSealer({
    required KeyManager keys,
    required Future<KeyId> Function(String notebookId) notebookKey,
    required String? Function() userId,
    PendingSealedStore? pending,
  })  : _keys = keys,
        _notebookKey = notebookKey,
        _userId = userId,
        _pending = pending ?? InMemoryPendingSealedStore();

  final KeyManager _keys;
  final Future<KeyId> Function(String notebookId) _notebookKey;
  final String? Function() _userId;
  final PendingSealedStore _pending;

  static String cardId(String notebookId, int revision,
          {required bool draft}) =>
      'card-$notebookId-$revision-${draft ? 'draft' : 'final'}';

  static String briefId(String notebookId, int revision) =>
      'brief-$notebookId-$revision';

  Future<String> _user() async {
    final user = _userId();
    if (user == null) throw StateError('A signed-in session is required');
    if (!_keys.isUnlocked || _keys.currentUserId != user) {
      // One Secure Enclave decrypt. Throws [KeyManagementException] while the
      // phone has not been unlocked since restart (the caller waits and
      // retries); false means this phone holds no key for the user.
      try {
        if (!await _keys.unlock(user)) throw const KeysMissingException();
      } on KeyManagementException catch (e) {
        // A wrapping key that is gone means this phone has no usable key: the
        // phrase is needed, as for no key at all. A phone not yet unlocked
        // since restart has the key and only has to wait.
        if (e.failure == KeyFailure.deviceKeyLost) {
          throw const KeysMissingException();
        }
        if (e.failure == KeyFailure.deviceLocked) {
          throw const KeysLockedException();
        }
        rethrow;
      }
    }
    return user;
  }

  RecordContext _cardContext(String user, String notebookId) => RecordContext(
        userId: user,
        notebookId: notebookId,
        table: cardTable,
        rowId: notebookId,
        fieldSet: cardFieldSet,
      );

  RecordContext _briefContext(String user, String fieldSet) => RecordContext(
        userId: user,
        table: briefTable,
        rowId: user,
        fieldSet: fieldSet,
      );

  // ── the card ──

  /// The card sealed for [notebookId] at [revision], if one is waiting for its
  /// save (a retry). Null otherwise.
  Future<SealedRecord?> pendingCard(
    String notebookId,
    int revision, {
    required bool draft,
  }) =>
      _pending.read(cardId(notebookId, revision, draft: draft));

  /// Seals [card] once and keeps the ciphertext until [forgetCard]. A second
  /// call for the same notebook, revision and kind returns the first record
  /// unchanged, whatever [card] now says: the retry replays identical bytes.
  Future<SealedRecord> sealCard(
    String notebookId,
    int revision,
    Map<String, dynamic> card, {
    required bool draft,
  }) async {
    final id = cardId(notebookId, revision, draft: draft);
    final waiting = await _pending.read(id);
    if (waiting != null) return waiting;
    final user = await _user();
    final keyId = await _notebookKey(notebookId);
    final payload = await _keys.encrypt(
      keyId: keyId,
      plaintext: utf8.encode(jsonEncode(card)),
      context: _cardContext(user, notebookId),
    );
    final record =
        SealedRecord(revision: revision, keyId: keyId, payload: payload);
    await _pending.write(id, record);
    return record;
  }

  Future<void> forgetCard(String notebookId, int revision,
          {required bool draft}) =>
      _pending.delete(cardId(notebookId, revision, draft: draft));

  /// The card in a `session_cards` row ([enc_v], [key_id] and [payload] as
  /// PostgREST returns them), or null for a plaintext row (the caller reads
  /// `card`).
  Future<Map<String, dynamic>?> openCard(
    String notebookId,
    Map<String, dynamic> row,
  ) async {
    if (row['enc_v'] != 1) return null;
    final payload = byteaFromJson(row['payload']);
    if (payload == null) {
      throw const FormatException('The stored card has no ciphertext');
    }
    final user = await _user();
    await _notebookKey(notebookId); // loads the key into the manager
    final clear = await _keys.decrypt(
      envelope: payload,
      context: _cardContext(user, notebookId),
    );
    final decoded = jsonDecode(utf8.decode(clear));
    if (decoded is! Map) {
      throw const FormatException('The stored card is not a card');
    }
    return decoded.cast<String, dynamic>();
  }

  // ── the brief ──

  Future<SealedRecord?> pendingBrief(String notebookId, int revision) =>
      _pending.read(briefId(notebookId, revision));

  /// Seals the brief and its audio once; see [sealCard].
  Future<SealedRecord> sealBrief(
    String notebookId,
    int revision,
    Map<String, dynamic> brief, {
    Uint8List? audio,
    int? sampleRate,
  }) async {
    final id = briefId(notebookId, revision);
    final waiting = await _pending.read(id);
    if (waiting != null) return waiting;
    final user = await _user();
    final keyId = _keys.userDataKeyId;
    final payload = await _keys.encrypt(
      keyId: keyId,
      plaintext: utf8.encode(jsonEncode(brief)),
      context: _briefContext(user, briefFieldSet),
    );
    final sealedAudio = audio == null || audio.isEmpty
        ? null
        : await _keys.encrypt(
            keyId: keyId,
            plaintext: audio,
            context: _briefContext(user, briefAudioFieldSet),
          );
    final record = SealedRecord(
      revision: revision,
      keyId: keyId,
      payload: payload,
      audio: sealedAudio,
      sampleRate: sampleRate,
    );
    await _pending.write(id, record);
    return record;
  }

  Future<void> forgetBrief(String notebookId, int revision) =>
      _pending.delete(briefId(notebookId, revision));

  /// The brief in a `session_briefs` row, or null for a plaintext row.
  Future<OpenedBrief?> openBrief(Map<String, dynamic> row) async {
    if (row['enc_v'] != 1) return null;
    final payload = byteaFromJson(row['payload']);
    if (payload == null) {
      throw const FormatException('The stored brief has no ciphertext');
    }
    final user = await _user();
    final clear = await _keys.decrypt(
      envelope: payload,
      context: _briefContext(user, briefFieldSet),
    );
    final decoded = jsonDecode(utf8.decode(clear));
    if (decoded is! Map) {
      throw const FormatException('The stored brief is not a brief');
    }
    final sealedAudio = byteaFromJson(row['audio']);
    final audio = sealedAudio == null || sealedAudio.isEmpty
        ? null
        : await _keys.decrypt(
            envelope: sealedAudio,
            context: _briefContext(user, briefAudioFieldSet),
          );
    return OpenedBrief(brief: decoded.cast<String, dynamic>(), audio: audio);
  }
}
