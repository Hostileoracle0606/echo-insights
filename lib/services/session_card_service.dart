import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import '../logic/forget_redaction.dart';
import '../logic/pseudonym/pseudonym_map.dart' show StandInSnapshot;
import '../models/entity.dart';
import '../models/session_card.dart';
import 'card_brief_sealing.dart';
import 'model_inputs.dart';
import 'pseudonym_service.dart';
import 'shared_log.dart';

/// Reads a notebook's `session_cards` row (`card`, `enc_v`, `payload`), or
/// null when there is none. A plaintext row (`enc_v` 0, a test account that
/// was never migrated) carries the card in `card`; an encrypted row carries
/// the ciphertext in `payload`, which [CardBriefSealer.openCard] opens.
typedef SessionCardReader = Future<Map<String, dynamic>?> Function(
    String notebookId);

/// Calls a Supabase RPC with the user's token and returns its JSON result.
typedef CardRpc = Future<Object?> Function(
  String fn, [
  Map<String, dynamic>? params,
]);

/// What the server holds for a notebook at a revision (LM-102): the answer of
/// `get_card_status`. [status] is `present`, `absent`, `stale` or `notFound`;
/// no card text is ever part of it.
class CardStatus {
  const CardStatus({
    required this.status,
    this.cardRevision,
    this.currentRevision,
    this.draft = false,
  });

  final String status;
  final int? cardRevision;
  final int? currentRevision;

  /// The stored card is a draft (written while the conversation went on),
  /// not the final one: a final close still has work to do.
  final bool draft;

  bool get isPresent => status == 'present';

  static CardStatus? fromJson(Object? json) {
    if (json is! Map || json['status'] is! String) return null;
    final card = json['cardRevision'];
    final current = json['currentRevision'];
    return CardStatus(
      status: json['status'] as String,
      cardRevision: card is int ? card : null,
      currentRevision: current is int ? current : null,
      draft: json['draft'] == true,
    );
  }
}

class SessionCardException implements Exception {
  final String message;
  final int? statusCode;

  /// The runtime's rejection code, e.g. `stale` or `providerUnavailable`.
  final String? code;

  const SessionCardException(this.message, {this.statusCode, this.code});

  @override
  String toString() => statusCode == null
      ? 'SessionCardException: $message'
      : 'SessionCardException ($statusCode${code == null ? '' : ' $code'}): '
          '$message';
}

/// The closing card for a conversation (LM-15): asks the notebook runtime to
/// write it (`POST /v1/notebooks/{id}/close`) and reads stored ones.
///
/// LM-93 (request v3, contracts/close-session-v3.md): the transcript is read
/// here, forgotten names redacted and the other names swapped on the device
/// (each turn once, from the swap cache), and sent with the request. The
/// runtime writes the card text and returns it; it reads and saves nothing.
/// Stand-ins are swapped back here, the card is sealed with the key module
/// ([CardBriefSealer]) and the ciphertext is saved through
/// `save_session_card_enc`. The sealed card waits on disk until the save is
/// answered, so a retry sends the same bytes and does not ask the model again.
class SessionCardService {
  final String _baseUrl;
  final Future<String?> Function() _accessTokenProvider;
  final http.Client _client;
  final SessionCardReader? _readCard;
  final Duration _retryBaseDelay;
  final ModelInputSource _inputs;
  final PseudonymService _pseudonyms;
  final SharedLog? _log;
  final CardRpc _rpc;
  final CardBriefSealer _sealer;
  final ForgetRedactor? _forgotten;

  /// Calls still running, by notebook: leaving a notebook fires one in the
  /// background and the closing card screen (LM-16) asks again on arrival,
  /// so both share one request instead of writing the card twice.
  final _inFlight = <String, Future<SessionCard?>>{};

  SessionCardService({
    required String baseUrl,
    required Future<String?> Function() accessTokenProvider,
    http.Client? client,
    required ModelInputSource inputs,
    required PseudonymService pseudonyms,
    SharedLog? log,
    required CardRpc rpc,
    required CardBriefSealer sealer,
    ForgetRedactor? forgotten,
    SessionCardReader? readCard,
    Duration retryBaseDelay = const Duration(milliseconds: 500),
  })  : _inputs = inputs,
        _pseudonyms = pseudonyms,
        _log = log,
        _rpc = rpc,
        _sealer = sealer,
        _forgotten = forgotten,
        _baseUrl = baseUrl.replaceFirst(RegExp(r'/$'), ''),
        _accessTokenProvider = accessTokenProvider,
        _client = client ?? http.Client(),
        _readCard = readCard,
        _retryBaseDelay = retryBaseDelay;

  /// Writes (or returns the current) card for [notebookId]. Null when the
  /// notebook's mode has no card yet (501) or the user said nothing to
  /// summarize (422). While a call for [notebookId] is running, returns that
  /// same future.
  Future<SessionCard?> close(String notebookId, {int maxRetries = 2}) {
    final running = _inFlight[notebookId];
    if (running != null) return running;
    final closing = _close(notebookId, maxRetries);
    _inFlight[notebookId] = closing;
    // whenComplete would hand the error to a second, unawaited future.
    void settle() {
      if (identical(_inFlight[notebookId], closing)) {
        _inFlight.remove(notebookId);
      }
    }

    closing.then((_) => settle(), onError: (Object _) => settle());
    return closing;
  }

  /// Asks the server whether a card exists for [notebookId] at [revision]
  /// (`get_card_status`), so a retried close does not pay for a second model
  /// call. Throws on a failed call or an unreadable answer.
  Future<CardStatus> cardStatus(String notebookId, int revision) async {
    final result = await _rpc('get_card_status', {
      'p_notebook_id': notebookId,
      'p_revision': revision,
    });
    final status = CardStatus.fromJson(result);
    if (status == null) {
      throw const FormatException('Invalid get_card_status response');
    }
    return status;
  }

  /// A draft of the card from the conversation so far, written in the
  /// background while it goes on (see CardDrafter). Best-effort: one
  /// attempt, never shared with [close]. Null when there is nothing to
  /// summarize yet or the mode has no card.
  Future<SessionCard?> draft(String notebookId) =>
      _close(notebookId, 0, draft: true);

  Future<SessionCard?> _close(
    String notebookId,
    int maxRetries, {
    bool draft = false,
  }) async {
    // A final card that went stale while it was written (a turn landed in
    // between) is asked for once more, as the runtime did before LM-56. So
    // is a card whose text uses a stand-in that no longer stands for the
    // same person (retired, or forgotten meanwhile): it is dropped unsaved.
    var staleNames = false;
    for (var pass = 0;; pass++) {
      final _Outcome outcome;
      try {
        outcome = await _closeOnce(notebookId, maxRetries, draft: draft);
      } on PseudonymResultStale {
        if (staleNames) rethrow;
        staleNames = true;
        pass--;
        continue;
      }
      if (outcome is! _Stale) return (outcome as _Done).card;
      if (draft || pass == 1) {
        throw const SessionCardException(
          'The conversation moved on while its card was written',
          statusCode: 409,
          code: 'stale',
        );
      }
    }
  }

  Future<_Outcome> _closeOnce(
    String notebookId,
    int maxRetries, {
    required bool draft,
  }) async {
    if (_baseUrl.isEmpty) {
      throw StateError('The secure notebook runtime is not configured');
    }
    final accessToken = await _accessTokenProvider();
    if (accessToken == null || accessToken.isEmpty) {
      throw StateError('A signed-in session is required');
    }
    final url = Uri.parse(
      '$_baseUrl/v1/notebooks/${Uri.encodeComponent(notebookId)}/close',
    );

    final input = await _inputs.card(notebookId);
    // Nothing the user said is left (none was said, or auto-forget took the
    // turns): nothing to write from. A card written earlier is kept, as the
    // runtime keeps it.
    if (!input.turns.any(
      (t) => t.speaker == 'user' && t.text.trim().isNotEmpty,
    )) {
      return _Done(_readCard == null ? null : await load(notebookId));
    }
    // LM-102: ask first. A card already stored for this revision is the
    // answer (a final, or for a draft request any card); nothing is sent to
    // the model again. If the question itself
    // fails, carry on: the save is keyed, so a repeat is safe.
    if (_readCard != null) {
      CardStatus? known;
      try {
        known = await cardStatus(notebookId, input.revision);
      } on Exception {
        known = null;
      }
      // A draft is not "done" for a final close; for a draft request any
      // card at this revision is enough.
      if (known != null && known.isPresent && (draft || !known.draft)) {
        final stored = await load(notebookId);
        if (stored != null) return _Done(stored);
      }
    }
    // LM-93: a card sealed for this revision that was never saved is saved
    // as it is (the same ciphertext), without asking the model again.
    final waiting = await _sealer.pendingCard(
      notebookId,
      input.revision,
      draft: draft,
    );
    if (waiting != null) {
      return _save(notebookId, waiting, draft: draft);
    }
    await _pseudonyms.syncGraph(input.candidates);
    final swapped = await _pseudonyms.swapTurns(
      [for (final t in input.turns) t.text],
      extras: [for (final e in input.candidates) e.name],
    );
    // Nobody signed in: the map can't swap, so nothing is sent.
    if (swapped == null) throw StateError('A signed-in session is required');
    // Names the user asked Lumen to forget are not in the name map, so they
    // would go as they were said: they are redacted here, before anything
    // leaves the phone (the runtime no longer does it, LM-93).
    final redact = await _redactor();
    // A turn that couldn't be swapped safely goes as "[omitted]"; a
    // candidate whose name couldn't is left out (the runtime remembers it
    // without a note). Clamped to the runtime's limits: a stand-in can be
    // longer than the name it replaced.
    final request = {
      'version': 3,
      if (draft) 'draft': true,
      'turns': clampTurns([
        for (var i = 0; i < input.turns.length; i++)
          (speaker: input.turns[i].speaker, text: redact(swapped.turns[i])),
      ]),
      'candidates': [
        for (var i = 0; i < input.candidates.length; i++)
          if (swapped.extras[i] != omittedText)
            {
              'key': entityKey(notebookId, input.candidates[i].id),
              'name': clampText(
                redact(swapped.extras[i]),
                appInputLimits.entityName,
              ),
              'type': input.candidates[i].type.name,
              'isNew': input.newEntityIds.contains(input.candidates[i].id),
            },
      ],
      'sourceRevision': input.revision,
    };
    // What is logged is the map that is encoded and sent (LM-57).
    unawaited(_log?.record(
      notebookId,
      draft ? SharedKind.draft : SharedKind.card,
      request,
    ));
    final body = jsonEncode(request);

    for (var attempt = 0; attempt <= maxRetries; attempt++) {
      final http.Response response;
      try {
        response = await _client.post(
          url,
          headers: {
            'accept': 'application/json',
            'authorization': 'Bearer $accessToken',
            'content-type': 'application/json',
          },
          body: body,
        );
      } on http.ClientException {
        if (attempt == maxRetries) rethrow;
        await Future<void>.delayed(_retryBaseDelay * (1 << attempt));
        continue;
      }

      final status = response.statusCode;
      if (status == 401 || status == 403) {
        throw StateError('The signed-in session is no longer valid');
      }
      if (status == 501 || status == 422) return const _Done(null);
      if ((status == 429 || status >= 500) && attempt < maxRetries) {
        await Future<void>.delayed(_retryBaseDelay * (1 << attempt));
        continue;
      }
      if (status != 200) {
        throw SessionCardException(
          'The notebook runtime could not write the session card',
          statusCode: status,
          code: _code(response.body),
        );
      }
      final decoded = jsonDecode(response.body);
      // Auto-forget trimmed this conversation: no card is written. The card
      // already stored (if any) stays.
      if (decoded is Map && decoded['status'] == 'unchanged') {
        return _Done(_readCard == null ? null : await load(notebookId));
      }
      if (decoded is! Map ||
          decoded['status'] != 'ready' ||
          decoded['card'] is! Map) {
        throw const FormatException('Invalid session-card response');
      }
      final card = (decoded['card'] as Map).cast<String, dynamic>();
      // Through JSON once more: the swap returns loosely typed maps.
      final real =
          jsonDecode(jsonEncode(await _swapBack(card, swapped.snapshot)))
              as Map<String, dynamic>;
      _putRealEntities(real, notebookId, input);
      // The revision the app read: the runtime's is the lower of that and the
      // notebook's, which is never lower than what the app read.
      real['sourceRevision'] = input.revision;
      // A card that is not a card is never sealed or saved.
      SessionCard.fromJson(real);
      final sealed = await _sealer.sealCard(
        notebookId,
        input.revision,
        real,
        draft: draft,
      );
      return _save(notebookId, sealed, draft: draft, card: real);
    }
    // Unreachable: the last attempt either returns or throws.
    throw const SessionCardException('The session card was not written');
  }

  /// Model-written text swapped back to real names, with the stand-ins as
  /// they were when the request was swapped ([PseudonymService.restore]).
  /// What identifies the card and the remember list's ids, names and types
  /// come from the database and stay as they are; only the notes in it are
  /// the model's.
  Future<Map<String, dynamic>> _swapBack(
    Map<String, dynamic> card,
    StandInSnapshot snapshot,
  ) async {
    const fixed = {
      'version',
      'notebookId',
      'conversationMode',
      'sourceRevision',
      'generatedAt',
      'remember',
    };
    final remember = card['remember'];
    final notes = [
      if (remember is List)
        for (final item in remember) item is Map ? item['note'] : null,
    ];
    // One call, so the whole card is checked against one state of the map.
    final back = await _pseudonyms.restore(snapshot, {
      'fields': {
        for (final e in card.entries)
          if (!fixed.contains(e.key)) e.key: e.value,
      },
      'notes': notes,
    }) as Map;
    final out = <String, dynamic>{
      for (final e in card.entries)
        e.key: fixed.contains(e.key) ? e.value : (back['fields'] as Map)[e.key],
    };
    if (remember is List) {
      final backNotes = back['notes'] as List;
      out['remember'] = [
        for (var i = 0; i < remember.length; i++)
          if (remember[i] is Map && backNotes[i] is String)
            {
              ...(remember[i] as Map).cast<String, dynamic>(),
              'note': backNotes[i]
            }
          else
            remember[i],
      ];
    }
    return out;
  }

  /// The names that redact forgotten people from what is sent.
  Future<String Function(String)> _redactor() async {
    final forgotten = _forgotten;
    String keep(String text) => text;
    if (forgotten == null) return keep;
    await forgotten.ensureLoaded();
    if (forgotten.isEmpty) return keep;
    return (String text) => text == omittedText ? text : forgotten.redact(text);
  }

  /// Puts the notebook's own ids, names and types into the remember list. The
  /// runtime named each item by its entity key and carried the stand-in name;
  /// nothing else about the entity came back. An item whose key matches no
  /// candidate is dropped.
  void _putRealEntities(
    Map<String, dynamic> card,
    String notebookId,
    CardInput input,
  ) {
    final byKey = {
      for (final e in input.candidates) entityKey(notebookId, e.id): e,
    };
    final remember = card['remember'];
    card['remember'] = [
      if (remember is List)
        for (final item in remember)
          if (item is Map)
            if (byKey[item['entityId']] case final Entity real)
              {
                'entityId': real.id,
                'name': real.name,
                'type': real.type.name,
                'note': item['note'],
                'isNew': item['isNew'] == true,
              },
    ];
  }

  /// Saves the sealed card (ciphertext only) with the user's token. The
  /// function checks the envelope's shape and size, the key and the revision
  /// (a final card must match the notebook's revision, a draft may not be
  /// ahead of it) and never decrypts. Returns the stored card, or stale.
  ///
  /// [card] is the plaintext when this call sealed it; when a retry sends the
  /// sealed bytes from an earlier attempt it is null and the stored card is
  /// read back.
  Future<_Outcome> _save(
    String notebookId,
    SealedRecord sealed, {
    required bool draft,
    Map<String, dynamic>? card,
  }) async {
    final result = await _rpc('save_session_card_enc', {
      'p_notebook_id': notebookId,
      'p_source_revision': sealed.revision,
      'p_key_id': sealed.keyId.toString(),
      'p_payload': byteaLiteral(sealed.payload),
      if (draft) 'p_draft': true,
    });
    if (result is Map && result['status'] == 'saved') {
      await _sealer.forgetCard(notebookId, sealed.revision, draft: draft);
      // stored false: a card for this revision (or a newer one) was already
      // there, so what is on the server is the answer.
      if (card != null && result['stored'] != false) {
        return _Done(SessionCard.fromJson(card));
      }
      return _Done(_readCard == null ? null : await load(notebookId));
    }
    if (result is Map && result['status'] == 'stale') {
      // The conversation moved on: this ciphertext is for a revision that is
      // no longer current, so it is dropped and the next pass seals afresh.
      await _sealer.forgetCard(notebookId, sealed.revision, draft: draft);
      return const _Stale();
    }
    // LM-102: a card for this revision is already stored and this one
    // differs. That is "already done", not a failure: hand back the stored one.
    if (result is Map && result['code'] == 'keyReused') {
      await _sealer.forgetCard(notebookId, sealed.revision, draft: draft);
      return _Done(_readCard == null ? null : await load(notebookId));
    }
    if (result is Map && result['code'] == 'notFound') {
      throw const SessionCardException(
        'The notebook was not found',
        statusCode: 404,
        code: 'notFound',
      );
    }
    if (result is Map && result['code'] == 'unknownKey') {
      throw const SessionCardException(
        'The notebook key is not registered',
        code: 'unknownKey',
      );
    }
    throw const FormatException('Invalid save_session_card_enc response');
  }

  /// The stored card for [notebookId], or null when none was written yet.
  Future<SessionCard?> load(String notebookId) async {
    final readCard = _readCard;
    if (readCard == null) {
      throw StateError('Stored session cards are not readable here');
    }
    final row = await readCard(notebookId);
    if (row == null) return null;
    final opened = await _sealer.openCard(notebookId, row);
    if (opened != null) return SessionCard.fromJson(opened);
    // A plaintext row: a test account that was never migrated.
    final card = row['card'];
    return card == null ? null : SessionCard.fromJson(card);
  }

  static String? _code(String body) {
    try {
      final decoded = jsonDecode(body);
      return decoded is Map && decoded['code'] is String
          ? decoded['code'] as String
          : null;
    } on FormatException {
      return null;
    }
  }
}

sealed class _Outcome {
  const _Outcome();
}

class _Done extends _Outcome {
  const _Done(this.card);
  final SessionCard? card;
}

class _Stale extends _Outcome {
  const _Stale();
}

/// How a v2 close names an entity (contracts/close-session-v2.md): an id is
/// the real name's slug, so it never goes in the body; this namespaced hash
/// does, and the runtime hashes the notebook's ids the same way.
String entityKey(String notebookId, String entityId) =>
    sha256.convert(utf8.encode('$notebookId:$entityId')).toString();
