import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../logic/forget_redaction.dart';
import '../models/session_brief.dart';
import 'card_brief_sealing.dart';
import 'model_inputs.dart';
import 'pseudonym_service.dart';
import 'shared_log.dart';

/// Calls a Supabase RPC and returns its JSON result.
typedef BriefRpc = Future<Object?> Function(
  String fn, [
  Map<String, dynamic>? params,
]);

/// What the server holds for a notebook at a revision (LM-102): the answer of
/// `get_brief_status`. [status] is `present`, `absent`, `stale` or `notFound`.
class BriefStatus {
  const BriefStatus({
    required this.status,
    this.briefRevision,
    this.currentRevision,
  });

  final String status;
  final int? briefRevision;
  final int? currentRevision;

  bool get isPresent => status == 'present';

  static BriefStatus? fromJson(Object? json) {
    if (json is! Map || json['status'] is! String) return null;
    final brief = json['briefRevision'];
    final current = json['currentRevision'];
    return BriefStatus(
      status: json['status'] as String,
      briefRevision: brief is int ? brief : null,
      currentRevision: current is int ? current : null,
    );
  }
}

/// Reads the user's `session_briefs` row (`source_notebook_id`,
/// `source_revision`, `created_at`, `played_at`, `sample_rate`, `audio`,
/// `enc_v`, `payload`, and the plaintext `brief` of an unmigrated row), or
/// null when there is none. One row per user (owner-only RLS).
typedef BriefRowReader = Future<Map<String, dynamic>?> Function();

class SessionBriefException implements Exception {
  const SessionBriefException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => statusCode == null
      ? 'SessionBriefException: $message'
      : 'SessionBriefException ($statusCode): $message';
}

/// The session brief (LM-40): asks the notebook runtime to write one
/// (`POST /v1/notebooks/{id}/brief`), reads the stored one, and marks it
/// played.
///
/// LM-93 (request v3, contracts/close-session-v3.md): the transcript and the
/// memory lists are read here, forgotten names redacted and the other names
/// swapped on the device; the runtime returns the brief text and saves
/// nothing. The names are swapped back, the real opening line alone goes back
/// for its audio, and the brief and the audio are sealed with the key module
/// ([CardBriefSealer]) and saved as ciphertext through `save_session_brief_enc`.
///
/// WHERE THE REAL NAME GOES: the spoken opening line is the one sentence with
/// the user's real names in it that Google's speech model hears (decided
/// 2026-12-12, LM-56 and LM-101; the privacy text says so). It is sent in the
/// speak request below, `_post(... SharedKind.briefSpeak ...)`, and nowhere else.
/// The longest opening line the runtime's speak step takes (client-input.mjs).
const speakLineCap = 200;

/// The longest opening line save_session_brief stores.
const savedLineCap = 160;

class SessionBriefService {
  SessionBriefService({
    required String baseUrl,
    required Future<String?> Function() accessTokenProvider,
    required BriefRpc rpc,
    required ModelInputSource inputs,
    required PseudonymService pseudonyms,
    required CardBriefSealer sealer,
    ForgetRedactor? forgotten,
    BriefRowReader? readBriefRow,
    Future<void> Function()? registerUserDataKey,
    SharedLog? log,
    http.Client? client,
  })  : _baseUrl = baseUrl.replaceFirst(RegExp(r'/$'), ''),
        _accessTokenProvider = accessTokenProvider,
        _rpc = rpc,
        _sealer = sealer,
        _forgotten = forgotten,
        _readBriefRow = readBriefRow,
        _registerUserDataKey = registerUserDataKey,
        _inputs = inputs,
        _pseudonyms = pseudonyms,
        _log = log,
        _client = client ?? http.Client();

  final String _baseUrl;
  final Future<String?> Function() _accessTokenProvider;
  final BriefRpc _rpc;
  final CardBriefSealer _sealer;
  final ForgetRedactor? _forgotten;
  final BriefRowReader? _readBriefRow;
  final Future<void> Function()? _registerUserDataKey;
  final ModelInputSource _inputs;
  final PseudonymService _pseudonyms;
  final SharedLog? _log;
  final http.Client _client;

  /// Writes the brief for [notebookId] (text, then audio, then the save).
  /// Errors are thrown; the caller logs them. A runtime rejection carries
  /// its status code, so the caller can tell one worth retrying.
  Future<void> requestBrief(String notebookId) async {
    // A brief whose text uses a stand-in that no longer stands for the same
    // person (retired, or forgotten meanwhile) is dropped unsaved and asked
    // for once more.
    try {
      await _requestOnce(notebookId);
    } on PseudonymResultStale {
      await _requestOnce(notebookId);
    }
  }

  /// Asks the server whether the brief for [notebookId] at [revision] is
  /// already stored (`get_brief_status`). Throws on a failed call or an
  /// unreadable answer.
  Future<BriefStatus> briefStatus(String notebookId, int revision) async {
    final result = await _rpc('get_brief_status', {
      'p_notebook_id': notebookId,
      'p_revision': revision,
    });
    final status = BriefStatus.fromJson(result);
    if (status == null) {
      throw const FormatException('Invalid get_brief_status response');
    }
    return status;
  }

  Future<void> _requestOnce(String notebookId) async {
    if (_baseUrl.isEmpty) {
      throw StateError('The secure notebook runtime is not configured');
    }
    final accessToken = await _accessTokenProvider();
    if (accessToken == null || accessToken.isEmpty) {
      throw StateError('A signed-in session is required');
    }
    final url = Uri.parse(
      '$_baseUrl/v1/notebooks/${Uri.encodeComponent(notebookId)}/brief',
    );

    final input = await _inputs.brief(notebookId);
    if (!input.turns.any(
      (t) => t.speaker == 'user' && t.text.trim().isNotEmpty,
    )) {
      // As the runtime answers: nothing to open with.
      throw const SessionBriefException(
        'Nothing was said to write a brief from',
        statusCode: 422,
      );
    }
    // LM-102: ask first. A brief already stored for this revision means
    // there is nothing to do; no model call is made. If the question itself
    // fails, carry on: the save is keyed, so a repeat is safe.
    try {
      if ((await briefStatus(notebookId, input.revision)).isPresent) return;
    } on Exception {
      // Unknown: go on and write it.
    }
    // LM-93: a brief sealed for this revision that was never saved is saved as
    // it is (the same ciphertext), without asking the model or speech again.
    final waiting = await _sealer.pendingBrief(notebookId, input.revision);
    if (waiting != null) {
      await _save(notebookId, waiting);
      return;
    }
    final previous = await _previousBrief(input);
    final questions = [
      for (final q in input.questions)
        if (q.questions.isNotEmpty) q,
    ];

    // Every text the model reads, swapped with one version of the map.
    final extras = <String>[];
    int take(String value) {
      extras.add(value);
      return extras.length - 1;
    }

    final followUpAt = input.followUps.map(take).toList();
    final questionAt = [
      for (final q in questions)
        (name: take(q.name), questions: q.questions.map(take).toList()),
    ];
    final topAt = [for (final e in input.topEntities) take(e.name)];
    final previousAt = previous == null
        ? null
        : (
            focus: previous.focus.map(take).toList(),
            thread: take(previous.openingThread),
          );

    await _pseudonyms.syncGraph(input.entities);
    final swapped = await _pseudonyms.swapTurns(
      [for (final t in input.turns) t.text],
      extras: extras,
    );
    // Nobody signed in: the map can't swap, so nothing is sent.
    if (swapped == null) throw StateError('A signed-in session is required');
    final out = swapped.extras;
    // Names the user asked Lumen to forget are not in the name map: they are
    // redacted here, before anything leaves the phone (LM-93).
    final redact = await _redactor();
    // A piece that couldn't be swapped safely is left out of a list (a turn
    // goes as "[omitted]"); everything is clamped to the runtime's limits.
    bool usable(int at) => out[at] != omittedText;
    String text(int at, int max) => clampText(redact(out[at]), max);

    final written =
        await _post(url, accessToken, notebookId, SharedKind.briefWrite, {
      'version': 3,
      'turns': clampTurns(
        [
          for (var i = 0; i < input.turns.length; i++)
            (speaker: input.turns[i].speaker, text: redact(swapped.turns[i])),
        ],
        spokenAt: [for (final t in input.turns) t.spokenAt],
      ),
      'previous': previousAt == null
          ? null
          : {
              'focus': [
                for (final at in previousAt.focus)
                  if (usable(at)) text(at, appInputLimits.focusText),
              ],
              'openingThread': usable(previousAt.thread)
                  ? text(previousAt.thread, appInputLimits.openingThread)
                  : '',
            },
      'followUps': [
        for (final at in followUpAt)
          if (usable(at)) text(at, appInputLimits.followUpText),
      ],
      'questions': [
        for (final at in questionAt)
          if (usable(at.name) && at.questions.any(usable))
            {
              'name': text(at.name, appInputLimits.entityName),
              'questions': [
                for (final q in at.questions)
                  if (usable(q)) text(q, appInputLimits.questionText),
              ],
            },
      ],
      'topEntities': [
        for (var i = 0; i < input.topEntities.length; i++)
          if (usable(topAt[i]))
            {
              'name': text(topAt[i], appInputLimits.entityName),
              'type': input.topEntities[i].type,
            },
      ],
      // Which words of the line the runtime writes are names, so the
      // speak step lets only those change.
      'standIns': swapped.snapshot.standIns.take(500).toList(),
      'sourceRevision': input.revision,
    });
    if (written['status'] == 'unchanged') return;
    final brief = written['brief'];
    final token = written['speakToken'];
    if (written['status'] != 'ready' || brief is! Map || token is! String) {
      throw const FormatException('Invalid session-brief response');
    }

    // The stand-ins as they were when this request was swapped; throws
    // PseudonymResultStale if one no longer stands for the same person.
    final real = (await _pseudonyms.restore(swapped.snapshot, {
      'focus': [
        for (final item in (brief['focus'] as List? ?? const []))
          if (item is String) item,
      ],
      'openingThread': (brief['openingThread'] as String?) ?? '',
      'openingLine': ((brief['openingLine'] as String?) ?? '').trim(),
    }) as Map)
        .cast<String, dynamic>();

    if (written['sourceRevision'] is! int) {
      throw const FormatException('Invalid session-brief response');
    }

    // The runtime speaks only the line it wrote, its stand-ins replaced by
    // names, with the token from the write; it hands back the line it spoke
    // (clamped to what the save accepts), and that is the line saved.
    //
    // A line that can't be spoken (longer than the speak step takes once the
    // real names are back, or refused by its check, e.g. a changed sentence
    // or an expired token) still saves its text, with no audio: the next
    // conversation opens with the standard clip (SessionBrief.usable needs
    // audio) and the focus and thread carry forward. Nothing is lost and
    // OpeningPrep sees a success, so it doesn't retry.
    final restoredLine = real['openingLine'] as String;
    String? audio;
    var sampleRate = 24000;
    if (restoredLine.length <= speakLineCap) {
      try {
        final spoken =
            await _post(url, accessToken, notebookId, SharedKind.briefSpeak, {
          'version': 3,
          'speak': {'openingLine': restoredLine, 'speakToken': token},
        });
        if (spoken['status'] == 'unchanged') return;
        final spokenAudio = spoken['audioBase64'];
        final spokenRate = spoken['sampleRate'];
        final line = spoken['openingLine'];
        final spokenRevision = spoken['sourceRevision'];
        if (spoken['status'] != 'ready' ||
            spokenAudio is! String ||
            spokenRate is! int ||
            line is! String ||
            spokenRevision is! int) {
          throw const FormatException('Invalid session-brief response');
        }
        audio = spokenAudio;
        sampleRate = spokenRate;
        real['openingLine'] = line;
      } on SessionBriefException catch (error) {
        if (error.statusCode != 403) rethrow;
      }
    }
    if (audio == null) {
      real['openingLine'] = restoredLine.length <= savedLineCap
          ? restoredLine
          : '${clampText(restoredLine, savedLineCap - 1).trimRight()}…';
    }

    // Seal once, keep the ciphertext until the save is answered, then save.
    // The brief's text and its audio are sealed under the user-data key; the
    // opening line is part of the sealed text, so it never reaches the
    // database in the clear.
    final sealed = await _sealer.sealBrief(
      notebookId,
      input.revision,
      real,
      audio: audio == null ? null : base64Decode(audio),
      sampleRate: sampleRate,
    );
    await _save(notebookId, sealed);
  }

  /// Saves a sealed brief with the user's token. The function checks shape,
  /// sizes and the key, and keeps the revision rules (a revision that isn't
  /// newer is not saved). It never decrypts.
  Future<void> _save(String notebookId, SealedRecord sealed) async {
    Future<Object?> call() => _rpc('save_session_brief_enc', {
          'p_notebook_id': notebookId,
          'p_source_revision': sealed.revision,
          'p_key_id': sealed.keyId.toString(),
          'p_payload': byteaLiteral(sealed.payload),
          // Null: no audio (a line that could not be spoken).
          'p_audio': sealed.audio == null ? null : byteaLiteral(sealed.audio!),
          'p_sample_rate': sealed.sampleRate ?? 24000,
        });
    var saved = await call();
    // The user-data key is derived on the phone; the server learns its id the
    // first time a brief is saved.
    if (saved is Map && saved['code'] == 'unknownKey') {
      final register = _registerUserDataKey;
      if (register == null) {
        throw const SessionBriefException('The brief key is not registered');
      }
      await register();
      saved = await call();
    }
    // "suppressed" (PR #60): the database refused a brief naming a removed or
    // forgotten name. The same to the app as "unchanged": done, not retried.
    // Kept for legacy (plaintext) accounts, whose save_session_brief checks
    // the brief's text. save_session_brief_enc cannot read a sealed brief and
    // never answers it: for a sealed brief the removed/forgotten-name check is
    // the brief Lambda's own redaction (redact_suppressed_text) of its input
    // on the write and of the opening line on the speak step.
    if (saved is Map &&
        (saved['status'] == 'saved' ||
            saved['status'] == 'unchanged' ||
            saved['status'] == 'suppressed')) {
      await _sealer.forgetBrief(notebookId, sealed.revision);
      return;
    }
    // LM-102: a brief for this revision is already stored and this one
    // differs: already done, not a failure.
    if (saved is Map && saved['code'] == 'keyReused') {
      await _sealer.forgetBrief(notebookId, sealed.revision);
      return;
    }
    if (saved is Map && saved['code'] == 'notFound') {
      throw const SessionBriefException(
        'The notebook was not found',
        statusCode: 404,
      );
    }
    throw const FormatException('Invalid save_session_brief_enc response');
  }

  Future<String Function(String)> _redactor() async {
    String keep(String text) => text;
    final forgotten = _forgotten;
    if (forgotten == null) return keep;
    await forgotten.ensureLoaded();
    if (forgotten.isEmpty) return keep;
    return (String text) => text == omittedText ? text : forgotten.redact(text);
  }

  /// The stored brief's focus and thread: read from the encrypted row when
  /// there is one (the server's copy is ciphertext), else what [input] holds.
  Future<({List<String> focus, String openingThread})?> _previousBrief(
    BriefInput input,
  ) async {
    final readRow = _readBriefRow;
    if (readRow == null) return input.previous;
    final row = await readRow();
    final opened = row == null ? null : await _sealer.openBrief(row);
    if (opened == null) return input.previous;
    return (
      focus: [
        for (final item in (opened.brief['focus'] as List? ?? const []))
          if (item is String && item.trim().isNotEmpty) item,
      ].take(10).toList(),
      openingThread: (opened.brief['openingThread'] as String?) ?? '',
    );
  }

  Future<Map<String, dynamic>> _post(
    Uri url,
    String accessToken,
    String notebookId,
    SharedKind kind,
    Map<String, dynamic> body,
  ) async {
    // The speak token is a credential: left out of the log (LM-57). The
    // speak request's line is the real one, and is labelled so in the log.
    final speak = body['speak'];
    unawaited(_log?.record(notebookId, kind, {
      ...body,
      if (speak is Map)
        'speak': {
          for (final e in speak.entries)
            if (e.key != 'speakToken') e.key: e.value,
        },
    }));
    final response = await _client.post(
      url,
      headers: {
        'accept': 'application/json',
        'authorization': 'Bearer $accessToken',
        'content-type': 'application/json',
      },
      body: jsonEncode(body),
    );
    if (response.statusCode != 200) {
      throw SessionBriefException(
        'The notebook runtime could not write the session brief',
        statusCode: response.statusCode,
      );
    }
    final decoded = jsonDecode(response.body);
    if (decoded is! Map) {
      throw const FormatException('Invalid session-brief response');
    }
    return decoded.cast<String, dynamic>();
  }

  /// The sign-in lookup: whether the account has history, and its brief.
  /// `get_session_brief` answers "returning" (and the brief of an unmigrated
  /// plaintext row); an encrypted row is opened here with the key module,
  /// because that function would hand back ciphertext as if it were audio.
  Future<SessionOpeningState> load() async {
    final result = await _rpc('get_session_brief');
    if (result is! Map) {
      throw const FormatException('Invalid get_session_brief response');
    }
    final readRow = _readBriefRow;
    final row = readRow == null ? null : await readRow();
    if (row != null && row['enc_v'] == 1) {
      final opened = await _sealer.openBrief(row);
      return SessionOpeningState(
        returning: result['returning'] == true,
        brief: opened == null
            ? null
            : SessionBrief(
                focus: [
                  for (final f in (opened.brief['focus'] as List? ?? const []))
                    '$f',
                ],
                openingThread: opened.brief['openingThread'] as String? ?? '',
                openingLine: opened.brief['openingLine'] as String? ?? '',
                createdAt: DateTime.parse(row['created_at'] as String),
                playedAt: row['played_at'] is String
                    ? DateTime.parse(row['played_at'] as String)
                    : null,
                pcm: opened.audio ?? Uint8List(0),
                sampleRate: (row['sample_rate'] as num?)?.toInt() ?? 24000,
              ),
      );
    }
    return SessionOpeningState.fromJson(result);
  }

  /// Marks the brief created at [createdAt] as played. The server matches
  /// the instant exactly, so it goes out in UTC with microseconds intact.
  Future<void> markPlayed(DateTime createdAt) async {
    await _rpc('mark_session_brief_played', {
      'p_created_at': createdAt.toUtc().toIso8601String(),
    });
  }
}
