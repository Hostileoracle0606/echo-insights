import '../logic/turn_state.dart' show Speaker;
import '../models/entity.dart';
import '../models/follow_up.dart';
import '../models/journal_state.dart';
import '../models/relation.dart';

typedef ExtractionConversationTurn = ({Speaker role, String text});

const defaultExtractionTokenBudget = 1800;
const _maxEntities = 20;
const _maxRelations = 30;
const _maxTurns = 4;

class ExtractionContext {
  final List<Entity> entities;
  final List<Relation> relations;
  final List<ExtractionConversationTurn> recentConversation;
  final FollowUp? answeringFollowUp;
  final int tokensUsed;
  final int budget;

  const ExtractionContext({
    required this.entities,
    required this.relations,
    required this.recentConversation,
    required this.answeringFollowUp,
    required this.tokensUsed,
    required this.budget,
  });
}

int estimateExtractionTokens(String text) {
  if (text.isEmpty) return 0;
  var tokens = 0;
  for (final word in text.split(RegExp(r'\s+'))) {
    if (word.isEmpty) continue;
    final estimated = (word.length / 4).ceil();
    tokens += estimated < 1 ? 1 : estimated;
  }
  return tokens;
}

String buildExtractionUserMessage(
  String text,
  ExtractionContext context,
) {
  final namesById = {
    for (final entity in context.entities) entity.id: entity.name,
  };
  final existingList = context.entities.isEmpty
      ? '(none yet)'
      : context.entities
          .map(
            (entity) =>
                '- ${entity.name} (${entity.type.name})${entity.description != null ? " - ${entity.description}" : ""}',
          )
          .join('\n');
  final relationList = context.relations.isEmpty
      ? '(none yet)'
      : context.relations
          .map(
            (relation) =>
                '- [${relation.id}] ${namesById[relation.source] ?? relation.source} --${relation.label}--> ${namesById[relation.target] ?? relation.target}',
          )
          .join('\n');
  final recentList = context.recentConversation.isEmpty
      ? '(none)'
      : context.recentConversation
          .map((turn) => '- ${turn.role.name}: ${turn.text}')
          .join('\n');
  final followUp = context.answeringFollowUp;
  final followUpSection = followUp == null
      ? ''
      : '''

QUESTION BEING ANSWERED (grounding only):
- ${followUp.question}${followUp.reason.isEmpty ? '' : ' — ${followUp.reason}'}''';

  return '''EXISTING ENTITIES (reuse these spellings for the same thing):
$existingList

EXISTING RELATIONS (each prefixed with its [id] — use these IDs verbatim in supersedes when contradicted):
$relationList

RECENT CONVERSATION (for pronoun resolution only — do NOT extract from these):
$recentList$followUpSection

NEW UTTERANCE:
"""$text"""''';
}

final _possessive = RegExp(r"(?<=\p{L})['\u2019]s(?![\p{L}\p{N}])", unicode: true);
final _wordBreak = RegExp(r'[^\p{L}\p{N}]+', unicode: true);

/// Lower-cased words of [text], single-spaced: a trailing 's is dropped and
/// any other punctuation (a hyphen, an em-dash) is a break, so "Priya's",
/// "Mary-Kate" and "Priya\u2014she" read as words. Letters of any script stay.
String _words(String text) => text
    .toLowerCase()
    .replaceAll(_possessive, '')
    .replaceAll(_wordBreak, ' ')
    .trim();

ExtractionContext compileExtractionContext({
  required String transcript,
  required JournalState state,
  required List<String> retrievedEntityIds,
  required List<ExtractionConversationTurn> recentTurns,
  FollowUp? answeringFollowUp,
  int budget = defaultExtractionTokenBudget,
  int Function(String text) countTokens = estimateExtractionTokens,
}) {
  final normalizedTranscript = _words(transcript);
  final exactIds = <String>[];
  // Whole words only ("Al" is not in "Alan"), and a one-word name needs three
  // characters: a short name would otherwise match inside everything.
  final paddedTranscript = ' $normalizedTranscript ';
  for (final entity in state.entities.values) {
    final normalized = _words(entity.name);
    final oneWord = !normalized.contains(' ');
    if (normalized.runes.length >= (oneWord ? 3 : 2) &&
        paddedTranscript.contains(' $normalized ')) {
      exactIds.add(entity.id);
    }
  }

  final candidateIds = <String>[
    ...exactIds,
    ...retrievedEntityIds.where((id) => !exactIds.contains(id)),
  ];
  final entities = <Entity>[];
  final relations = <Relation>[];
  final turns = <ExtractionConversationTurn>[];
  FollowUp? includedFollowUp;

  ExtractionContext snapshot() {
    final partial = ExtractionContext(
      entities: List.unmodifiable(entities),
      relations: List.unmodifiable(relations),
      recentConversation: List.unmodifiable(turns),
      answeringFollowUp: includedFollowUp,
      tokensUsed: 0,
      budget: budget,
    );
    return ExtractionContext(
      entities: partial.entities,
      relations: partial.relations,
      recentConversation: partial.recentConversation,
      answeringFollowUp: partial.answeringFollowUp,
      tokensUsed: countTokens(buildExtractionUserMessage(transcript, partial)),
      budget: budget,
    );
  }

  bool fits() => snapshot().tokensUsed <= budget;

  // The finalized utterance is never truncated. If it consumes the budget on
  // its own, no grounding material is added.
  if (fits()) {
    for (final id in candidateIds) {
      if (entities.length >= _maxEntities) break;
      final entity = state.entities[id];
      if (entity == null || entities.any((item) => item.id == id)) continue;
      entities.add(entity);
      // One that does not fit is skipped: a smaller one behind it may.
      if (!fits()) entities.removeLast();
    }

    final keptIds = entities.map((entity) => entity.id).toSet();
    final candidates = state.relations.values
        .where(
          (relation) =>
              relation.isActive &&
              keptIds.contains(relation.source) &&
              keptIds.contains(relation.target),
        )
        .toList()
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    for (final relation in candidates) {
      if (relations.length >= _maxRelations) break;
      relations.add(relation);
      if (!fits()) {
        relations.removeLast();
        break;
      }
    }

    if (answeringFollowUp != null) {
      includedFollowUp = answeringFollowUp;
      if (!fits()) includedFollowUp = null;
    }

    // Iterate newest-first, prepend each accepted turn, and therefore keep the
    // selected tail in chronological order for pronoun resolution.
    for (final turn in recentTurns.reversed) {
      if (turns.length >= _maxTurns) break;
      turns.insert(0, turn);
      if (!fits()) {
        turns.removeAt(0);
        break;
      }
    }
  }

  return snapshot();
}
