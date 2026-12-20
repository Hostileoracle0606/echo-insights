import 'package:supabase_flutter/supabase_flutter.dart';

import '../models/entity.dart';
import 'notebook_commit_service.dart' show NotebookSealer;
import 'transcript_store.dart' show TurnSealer, openTurnIfSealed;

/// One conversation turn as the closing card and the brief read it.
typedef InputTurn = ({String speaker, String text, String? spokenAt});

/// What the closing card is written from (LM-56): read on the device, so
/// the names in it can be swapped before it is sent.
class CardInput {
  const CardInput({
    required this.revision,
    required this.turns,
    required this.candidates,
    this.newEntityIds = const {},
  });

  /// The notebook's revision, read before [turns].
  final int revision;

  /// Oldest first.
  final List<InputTurn> turns;

  /// The notebook's entities the card may remember, most mentioned first.
  final List<Entity> candidates;

  /// Which of [candidates] only this conversation mentions (their
  /// `user_entities.notebook_count` is 1). The runtime used to read this from
  /// the database; since LM-93 the app says it.
  final Set<String> newEntityIds;
}

/// What the session brief is written from (LM-56).
class BriefInput {
  const BriefInput({
    required this.revision,
    required this.turns,
    required this.previous,
    required this.followUps,
    required this.questions,
    required this.topEntities,
    required this.entities,
  });

  final int revision;
  final List<InputTurn> turns;

  /// The stored brief's focus and thread, or null.
  final ({List<String> focus, String openingThread})? previous;
  final List<String> followUps;
  final List<({String name, List<String> questions})> questions;
  final List<({String name, String type})> topEntities;

  /// The entities behind [questions] and [topEntities], for the name map.
  final List<Entity> entities;
}

/// Reads what the model calls need, as the signed-in user (owner-only RLS).
abstract interface class ModelInputSource {
  Future<CardInput> card(String notebookId);
  Future<BriefInput> brief(String notebookId);
}

/// What the runtime accepts in a v2 body (client-input.mjs inputLimits):
/// about 1.25 times the database's own caps, so a stand-in longer than the
/// name it replaced fits. Everything the app sends is clamped to these.
const appInputLimits = (
  turns: 1000,
  turnText: 25000,
  totalTurnChars: 125000,
  entityName: 250,
  followUpText: 1250,
  questionText: 625,
  focusText: 625,
  openingThread: 1250,
);

/// [text] cut to at most [max] UTF-16 code units, never between the two
/// halves of a surrogate pair (an emoji or a rare CJK character).
String clampText(String text, int max) {
  if (text.length <= max) return text;
  var end = max;
  final last = text.codeUnitAt(end - 1);
  if (last >= 0xD800 && last <= 0xDBFF) end -= 1;
  return text.substring(0, end);
}

/// Turns as the runtime takes them (`speaker`, `text`, `spokenAt`), each
/// clamped, the oldest dropped first if the total would be too long.
List<Map<String, dynamic>> clampTurns(
  List<({String speaker, String text})> turns, {
  List<String?>? spokenAt,
}) {
  final out = <Map<String, dynamic>>[];
  var total = 0;
  for (var i = turns.length - 1; i >= 0; i--) {
    final text = clampText(turns[i].text, appInputLimits.turnText);
    if (out.isNotEmpty && total + text.length > appInputLimits.totalTurnChars) {
      break;
    }
    if (out.length == appInputLimits.turns) break;
    total += text.length;
    out.insert(0, {
      'speaker': turns[i].speaker,
      'text': text,
      if (spokenAt?[i] != null) 'spokenAt': spokenAt![i],
    });
  }
  return out;
}

/// How many remember candidates the app names for the card: the runtime
/// keeps 8 (validate.mjs), chosen by the same order; the rest is slack for
/// ties and for entities the runtime sees differently.
const cardCandidateCount = 20;

/// How much transcript the app sends, newest first: the model reads the
/// last 24 000 characters (validate.mjs limits.transcriptChars).
const transcriptSendChars = 30000;

/// The newest turns, oldest first, up to about [maxChars] of text (always
/// at least the newest turn).
List<InputTurn> recentTurns(List<InputTurn> turns,
    {int maxChars = transcriptSendChars}) {
  final kept = <InputTurn>[];
  var total = 0;
  for (var i = turns.length - 1; i >= 0; i--) {
    total += turns[i].text.length;
    if (kept.isNotEmpty && total > maxChars) break;
    kept.insert(0, turns[i]);
  }
  return kept;
}

/// A `conversation_turns` row as the model reads it: with forgotten names
/// redacted (LM-63, `context_text`), never the verbatim words the
/// transcript view shows.
InputTurn inputTurnFromRow(Map<String, dynamic> row) => (
      speaker: row['speaker'] == 'user' ? 'user' : 'assistant',
      text: (row['context_text'] as String?) ?? row['text'] as String,
      spokenAt: row['spoken_at'] as String?,
    );

class SupabaseModelInputs implements ModelInputSource {
  /// [graph], when given (LM-94), reads the notebook's rows through the
  /// phone's opener: the conversation's follow-ups and entries are ciphertext
  /// and are opened there. MVP (2026-12-18): memory is readable by the server
  /// again, so which candidates are new and the user's top entities come from
  /// `user_entities`, as before LM-94.
  ///
  SupabaseModelInputs(this._client, {NotebookSealer? graph, TurnSealer? turns})
      : _graph = graph,
        _sealedTurns = turns;

  final SupabaseClient _client;
  final NotebookSealer? _graph;
  final TurnSealer? _sealedTurns;

  Future<int> _revision(String notebookId) async {
    final row = await _client
        .from('notebooks')
        .select('revision')
        .eq('id', notebookId)
        .single();
    return (row['revision'] as num).toInt();
  }

  Future<List<InputTurn>> _turns(String notebookId) async {
    final rows = await _client
        .from('conversation_turns')
        .select('turn_id, speaker, text, spoken_at, context_text, enc_v, payload')
        .eq('notebook_id', notebookId)
        .order('spoken_at', ascending: false)
        .order('turn_id', ascending: false)
        .limit(1000);
    return recentTurns([
      for (final row in rows.reversed)
        inputTurnFromRow(await openTurnIfSealed(_sealedTurns, notebookId, row)),
    ]);
  }

  static Entity _entity(Map<String, dynamic> row) => Entity(
        id: row['id'] as String,
        name: row['name'] as String,
        type: EntityType.values.firstWhere(
          (t) => t.name == row['type'],
          orElse: () => EntityType.other,
        ),
        description: row['description'] as String?,
        metadata:
            (row['metadata'] as Map?)?.cast<String, dynamic>() ?? const {},
        mentions: (row['mentions'] as num?)?.toInt() ?? 0,
        firstSeen: DateTime.fromMillisecondsSinceEpoch(0),
        lastSeen: DateTime.tryParse('${row['last_seen']}') ??
            DateTime.fromMillisecondsSinceEpoch(0),
      );

  /// The ids among [ids] whose `user_entities.notebook_count` is 1.
  Future<Set<String>> _newEntityIds(List<String> ids) async {
    if (ids.isEmpty) return const {};
    final rows = await _client
        .from('user_entities')
        .select('id, notebook_count')
        .inFilter('id', ids);
    return {
      for (final row in rows)
        if ((row['notebook_count'] as num?)?.toInt() == 1) row['id'] as String,
    };
  }

  /// The order the runtime's `rememberCandidates` used: mentions, then the
  /// most recent, then id.
  static List<Entity> _candidates(Iterable<Entity> entities) {
    final sorted = entities.toList()
      ..sort((a, b) {
        final byMentions = b.mentions.compareTo(a.mentions);
        if (byMentions != 0) return byMentions;
        final bySeen = b.lastSeen.compareTo(a.lastSeen);
        return bySeen != 0 ? bySeen : a.id.compareTo(b.id);
      });
    return sorted.take(cardCandidateCount).toList();
  }

  Future<CardInput> _cardFromGraph(String notebookId, NotebookSealer graph) async {
    final revision = await _revision(notebookId);
    final (turns, snapshot) =
        await (_turns(notebookId), graph.readSnapshot(notebookId)).wait;
    final candidates = _candidates(snapshot?.state.entities.values ?? const []);
    return CardInput(
      revision: revision,
      turns: turns,
      candidates: candidates,
      newEntityIds: await _newEntityIds([for (final c in candidates) c.id]),
    );
  }

  @override
  Future<CardInput> card(String notebookId) async {
    final graph = _graph;
    if (graph != null) return _cardFromGraph(notebookId, graph);
    // The revision first: a turn saved after it may be missing from the
    // turns, so the card must not claim to cover it.
    final revision = await _revision(notebookId);
    // Independent reads, after the revision: together (M3).
    final (turns, rows) = await (
      _turns(notebookId),
      // The runtime's order (validate.mjs rememberCandidates): mentions,
      // then the most recent, then id.
      _client
          .from('entities')
          .select('id, name, type, description, metadata, mentions, last_seen')
          .eq('notebook_id', notebookId)
          .order('mentions', ascending: false)
          .order('last_seen', ascending: false)
          .order('id', ascending: true)
          .limit(cardCandidateCount),
    ).wait;
    final candidates = [for (final row in rows) _entity(row)];
    return CardInput(
      revision: revision,
      turns: turns,
      candidates: candidates,
      newEntityIds: await _newEntityIds([for (final c in candidates) c.id]),
    );
  }

  Future<BriefInput> _briefFromGraph(
      String notebookId, NotebookSealer graph) async {
    final revision = await _revision(notebookId);
    final (turns, stored, snapshot) = await (
      _turns(notebookId),
      _client.from('session_briefs').select('brief').maybeSingle(),
      graph.readSnapshot(notebookId),
    ).wait;
    final state = snapshot?.state;
    final entities = state?.entities.values.toList() ?? const <Entity>[];
    final byRecent = [...entities]
      ..sort((a, b) => b.lastSeen.compareTo(a.lastSeen));
    final withQuestions = [
      for (final e in byRecent)
        if ((e.questions ?? const []).any((q) => q.trim().isNotEmpty)) e,
    ].take(10).toList();
    // The user's whole graph, not this notebook only (readable memory).
    final topRows = await _client
        .from('user_entities')
        .select('id, name, type, description, mentions')
        .order('mentions', ascending: false)
        .limit(15);
    final top = [for (final row in topRows) _entity(row)];

    ({List<String> focus, String openingThread})? previous;
    final brief = stored?['brief'];
    if (brief is Map) {
      previous = (
        focus: [
          for (final item in (brief['focus'] as List?) ?? const [])
            if (item is String && item.trim().isNotEmpty) item,
        ].take(10).toList(),
        openingThread: (brief['openingThread'] as String?) ?? '',
      );
    }
    final open = [
      for (final f in state?.followUps ?? const [])
        if (!f.answered && f.question.trim().isNotEmpty) f,
    ]..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return BriefInput(
      revision: revision,
      turns: turns,
      previous: previous,
      followUps: [for (final f in open.take(10)) f.question],
      questions: [
        for (final e in withQuestions)
          (
            name: e.name,
            questions: [
              for (final q in e.questions!)
                if (q.trim().isNotEmpty) q,
            ].take(20).toList(),
          ),
      ],
      topEntities: [for (final e in top) (name: e.name, type: e.type.name)],
      entities: [...withQuestions, ...top],
    );
  }

  @override
  Future<BriefInput> brief(String notebookId) async {
    final graph = _graph;
    if (graph != null) return _briefFromGraph(notebookId, graph);
    final revision = await _revision(notebookId);
    final results = await Future.wait<Object?>([
      _turns(notebookId),
      _client.from('session_briefs').select('brief').maybeSingle(),
      _client
          .from('follow_ups')
          .select('question')
          .eq('answered', false)
          .order('created_at', ascending: false)
          .limit(10),
      _client
          .from('entities')
          .select('id, name, type, description, metadata, questions')
          .not('questions', 'is', null)
          .order('last_seen', ascending: false)
          .limit(10),
      _client
          .from('user_entities')
          .select('id, name, type, description, mentions')
          .order('mentions', ascending: false)
          .limit(15),
    ]);
    final turns = results[0] as List<InputTurn>;
    final stored = (results[1] as Map?)?['brief'];
    final followUps = results[2] as List;
    final questionRows = (results[3] as List).cast<Map<String, dynamic>>();
    final topRows = (results[4] as List).cast<Map<String, dynamic>>();

    ({List<String> focus, String openingThread})? previous;
    if (stored is Map) {
      previous = (
        focus: [
          for (final item in (stored['focus'] as List?) ?? const [])
            if (item is String && item.trim().isNotEmpty) item,
        ].take(10).toList(),
        openingThread: (stored['openingThread'] as String?) ?? '',
      );
    }
    return BriefInput(
      revision: revision,
      turns: turns,
      previous: previous,
      followUps: [
        for (final row in followUps)
          if (row['question'] is String &&
              (row['question'] as String).trim().isNotEmpty)
            row['question'] as String,
      ],
      questions: [
        for (final row in questionRows)
          if ((row['questions'] as List?)?.whereType<String>().isNotEmpty ??
              false)
            (
              name: row['name'] as String,
              questions: (row['questions'] as List)
                  .whereType<String>()
                  .where((q) => q.trim().isNotEmpty)
                  .take(20)
                  .toList(),
            ),
      ],
      topEntities: [
        for (final row in topRows)
          (name: row['name'] as String, type: row['type'] as String),
      ],
      entities: [
        for (final row in [...questionRows, ...topRows]) _entity(row),
      ],
    );
  }
}
