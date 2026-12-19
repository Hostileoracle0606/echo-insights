import '../models/entity.dart';
import '../models/journal_entry.dart';
import '../models/journal_state.dart';

/// What the merge, the extraction handover and the card need to know about
/// the people the user forgot, asked on the phone (LM-94, LM-96).
///
/// The server cannot ask this question any more: it holds only ciphertext, so
/// the server-side redaction function and the suppression checks in `_commit_apply_turn`
/// cannot run there. Everything that used to call them calls this instead,
/// before anything leaves the phone and before anything is sealed.
///
/// **LM-96 owns the real implementation.** Today the only implementation is
/// `ForgetRedactor` (LM-63): keyed hashes of forgotten slugs, kept in the
/// Keychain of this phone. It is filled by this phone's own forgets, not read
/// back from the encrypted `forget_entries` list, so a second phone or a
/// reinstall starts with an empty list until LM-96/LM-105 build that read.
/// What a forgotten name becomes, as in the database's `_redact_text`.
const forgottenStandIn = 'someone';

abstract interface class ForgottenText {
  /// True when nobody is forgotten (every method below is then a no-op).
  bool get isEmpty;

  /// Loads the list for the signed-in user (a no-op for an in-memory list).
  Future<void> ensureLoaded();

  /// [text] with every forgotten name replaced by "someone".
  String redact(String text);

  /// [text] with forgotten names of TWO OR MORE words replaced, for words that
  /// are stored (the saved transcript, a journal entry). One-word names are
  /// left (R34): erasing "Will" or "May" from saved words would change
  /// ordinary words. Use [redact] for what Lumen or a model reads.
  String redactSaved(String text);

  /// Whether [text] names someone forgotten.
  bool names(String text);

  /// Every string in [value], keys included, redacted (free-form JSON such as
  /// entity metadata).
  Object? redactJson(Object? value);

  /// Whether any string in [value], keys included, names someone forgotten.
  bool jsonNames(Object? value);

  /// Whether [slug] (the slug of a name, or an id made from one) is itself on
  /// the forgotten list.
  bool hasSlug(String slug);

  /// Like [hasSlug], but only for a forgotten name of two or more words: the
  /// kind erased from saved words (R34).
  bool hasSavedSlug(String slug);

  /// [state] with the forgotten people gone and their names redacted in every
  /// other text: what may be sent to a model or shown.
  JournalState redactState(JournalState state);
}

/// Nobody is forgotten. For tests and for a phone with an empty list.
class NoForgottenText implements ForgottenText {
  const NoForgottenText();

  @override
  bool get isEmpty => true;

  @override
  Future<void> ensureLoaded() async {}

  @override
  String redact(String text) => text;

  @override
  String redactSaved(String text) => text;

  @override
  bool names(String text) => false;

  @override
  Object? redactJson(Object? value) => value;

  @override
  bool jsonNames(Object? value) => false;

  @override
  bool hasSlug(String slug) => false;

  @override
  bool hasSavedSlug(String slug) => false;

  @override
  JournalState redactState(JournalState state) => state;
}

/// A forgotten list held in memory, matching whole words case-insensitively.
/// **A simple stand-in for tests and for LM-96's interface**, not the shipped
/// matcher: it has none of LM-96's rules (four-token names, non-Latin names,
/// capitalized single words). Production uses `ForgetRedactor`.
class SimpleForgottenText implements ForgottenText {
  SimpleForgottenText(Iterable<String> names)
      : _names = [
          for (final n in names)
            if (n.trim().isNotEmpty) n.trim(),
        ];

  final List<String> _names;

  @override
  bool get isEmpty => _names.isEmpty;

  @override
  Future<void> ensureLoaded() async {}

  @override
  String redact(String text) {
    var out = text;
    for (final name in _names) {
      out = out.replaceAll(
        RegExp('(?<![\\p{L}\\p{N}])${RegExp.escape(name)}(?![\\p{L}\\p{N}])',
            caseSensitive: false, unicode: true),
        'someone',
      );
    }
    return out;
  }

  @override
  String redactSaved(String text) => redact(text);

  @override
  bool names(String text) => redact(text) != text;

  @override
  Object? redactJson(Object? value) => switch (value) {
        final String s => redact(s),
        final List<Object?> l => [for (final v in l) redactJson(v)],
        final Map<Object?, Object?> m => <String, dynamic>{
            for (final e in m.entries) redact('${e.key}'): redactJson(e.value),
          },
        _ => value,
      };

  @override
  bool jsonNames(Object? value) => switch (value) {
        final String s => names(s),
        final List<Object?> l => l.any(jsonNames),
        final Map<Object?, Object?> m =>
          m.entries.any((e) => names('${e.key}') || jsonNames(e.value)),
        _ => false,
      };

  @override
  bool hasSlug(String slug) =>
      _names.any((n) => n.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '-') == slug);

  @override
  bool hasSavedSlug(String slug) =>
      hasSlug(slug) && slug.split('-').where((w) => w.isNotEmpty).length >= 2;

  @override
  JournalState redactState(JournalState state) => state.copyWith(
        entities: {
          for (final e in state.entities.values)
            e.id: Entity(
              id: e.id,
              name: redact(e.name),
              type: e.type,
              description: e.description == null ? null : redact(e.description!),
              descriptionSource: e.descriptionSource,
              metadata: (redactJson(e.metadata) as Map).cast<String, dynamic>(),
              mentions: e.mentions,
              firstSeen: e.firstSeen,
              lastSeen: e.lastSeen,
              questions: e.questions == null
                  ? null
                  : [for (final q in e.questions!) redact(q)],
            ),
        },
        entries: [
          for (final e in state.entries)
            JournalEntry(
              id: e.id,
              text: redact(e.text),
              createdAt: e.createdAt,
              entityIds: e.entityIds,
              relationIds: e.relationIds,
            ),
        ],
      );
}
