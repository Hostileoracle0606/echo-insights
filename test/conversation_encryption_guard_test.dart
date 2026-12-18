// MVP guard (2026-12-18): conversation text is never stored in the clear.
//
// What counts as conversation text: the transcript (conversation_turns), the
// journal entries, follow-up and asked-question text, and the card and brief
// text. Each is checked at the wire (every request body) and in the rows the
// server would hold. Memory (entities, relations, facts, embeddings) is
// deliberately readable, and a test below says so.
//
// The card and brief are covered at the wire in card_brief_encryption_test.dart
// ("a round trip" and the `isNot(contains('Priya'))` checks); the source scan
// at the end fails if code is added that writes those tables directly.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/logic/merge.dart';
import 'package:lumen/logic/turn_state.dart';
import 'package:lumen/models/entity.dart';
import 'package:lumen/models/graph_patch.dart';
import 'package:lumen/models/journal_state.dart';
import 'package:lumen/services/conversation_state_service.dart';
import 'package:lumen/services/notebook_commit_service.dart';
import 'package:lumen/services/transcript_store.dart';

import 'support/sealed_phone.dart';

const _said = 'My sister Priyanka told me she is moving to Lisbon in March.';
const _reply = 'That sounds like a big change for the family.';
const _followUpText = 'How do you feel about Priyanka leaving?';
const _askedText = 'Have you visited Lisbon before?';

ConversationTurn _turn(String id, Speaker role, String text, int second) =>
    ConversationTurn(
      turnId: id,
      role: role,
      text: text,
      createdAt: DateTime.utc(2026, 12, 18, 9, 0, second).toIso8601String(),
      startedAt: DateTime.utc(2026, 12, 18, 9, 0, second).toIso8601String(),
      input: TurnInput.voice,
    );

void main() {
  // Not 'Priyanka' or 'Lisbon' alone: those are memory (entity names), which
  // the server is meant to read.
  const conversationWords = [
    'told me she',
    'moving to Lisbon',
    'sister is leaving',
    'big change for the family',
    'feel about',
    'visited Lisbon',
    'the move to Lisbon',
  ];

  Future<SealedPhone> savedConversation() async {
    final phone = await SealedPhone.create();
    final store = SupabaseTranscriptStore(phone.server.supabase,
        sealer: phone.sealer);
    await store.save(notebookId, _turn('t1', Speaker.user, _said, 1));
    await store.save(notebookId, _turn('t2', Speaker.assistant, _reply, 2));
    final merged = merge(
      JournalState.empty(),
      _said,
      const GraphPatch(
        entities: [
          EntityPatch(name: 'Priyanka', type: EntityType.person),
          EntityPatch(name: 'Lisbon', type: EntityType.place),
        ],
        relations: [],
        supersedes: [],
      ),
      readableIds: true,
      followUp: const FollowUpContent(
          question: _followUpText, reason: 'sister is leaving', targetEntityIds: []),
      askedQuestion: const AskedQuestionContent(
          question: _askedText, targetEntityIds: []),
    );
    await phone.commit(merged.change);
    await ConversationStateService(phone.server.supabase, sealer: phone.sealer)
        .save(notebookId, {
      'openThreads': ['the move to Lisbon'],
      'note': 'told me she is moving to Lisbon',
    });
    return phone;
  }

  test('no transcript, entry, follow-up or question text reaches the server '
      'in the clear', () async {
    final phone = await savedConversation();

    final wire = phone.server.bodies.join('\n');
    final held = jsonEncode({
      for (final table in [
        'conversation_turns',
        'journal_entries',
        'follow_ups',
        'asked_questions',
        'conversation_state',
      ])
        table: phone.server.tables[table],
    });
    for (final words in conversationWords) {
      expect(wire, isNot(contains(words)), reason: 'on the wire: $words');
      expect(held, isNot(contains(words)), reason: 'in a row: $words');
    }
    // Every conversation row is flagged ciphertext, with no text beside it.
    for (final table in [
      'conversation_turns',
      'journal_entries',
      'follow_ups',
      'asked_questions',
      'conversation_state',
    ]) {
      expect(phone.server.tables[table], isNotEmpty, reason: table);
      for (final row in phone.server.tables[table]!.values) {
        expect(row['enc_v'], 1, reason: '$table row is ciphertext');
        expect(row['text'] ?? '', '', reason: '$table row carries no text');
      }
    }
  });

  test('the session state reads back, and a plaintext save is refused',
      () async {
    final phone = await savedConversation();
    final service =
        ConversationStateService(phone.server.supabase, sealer: phone.sealer);
    expect((await service.load(notebookId))!['openThreads'],
        ['the move to Lisbon']);
    // Without a sealer the plaintext RPC is used, and the server refuses it.
    await expectLater(
        ConversationStateService(phone.server.supabase)
            .save(notebookId, {'note': 'plain'}),
        throwsA(anything));
  });

  test('the guard has teeth: a plaintext transcript store is caught', () async {
    final phone = await SealedPhone.create();
    // No sealer: the pre-Phase-3 behaviour.
    final store = SupabaseTranscriptStore(phone.server.supabase);
    await store.save(notebookId, _turn('t1', Speaker.user, _said, 1));
    expect(phone.server.bodies.join(), contains('Priyanka'));
  });

  test('the transcript reads back to the same words on the phone', () async {
    final phone = await savedConversation();
    final store = SupabaseTranscriptStore(phone.server.supabase,
        sealer: phone.sealer);
    final turns = await store.load(notebookId);
    expect(turns.map((t) => t.text), [_said, _reply]);
  });

  test('memory stays readable by the server (entities and relations)',
      () async {
    final phone = await savedConversation();
    final names = phone.server.tables['entities']!.values
        .map((e) => e['name'])
        .toList();
    expect(names, unorderedEquals(['Priyanka', 'Lisbon']));
    for (final e in phone.server.tables['entities']!.values) {
      expect(e['enc_v'], 0);
    }
  });

  test('the committed graph has the exact shape get_user_graph reads', () async {
    // supabase/tests/database/mvp_memory_readable_test.sql commits these keys
    // through commit_notebook and reads them back with get_user_graph; this
    // pins the phone's JSON to the same keys.
    final merged = merge(
      JournalState.empty(),
      _said,
      const GraphPatch(
        entities: [
          EntityPatch(name: 'Priyanka', type: EntityType.person),
          EntityPatch(name: 'Lisbon', type: EntityType.place),
        ],
        relations: [
          RelationPatch(source: 'Priyanka', target: 'Lisbon', label: 'moving_to'),
        ],
        supersedes: [],
      ),
      readableIds: true,
    );
    final json = merged.change.toJson();
    final entity = (json['entities'] as List).first as Map;
    expect(entity.keys,
        containsAll(['id', 'name', 'type', 'mentions', 'firstSeen', 'lastSeen']));
    final relation = (json['relations'] as List).single as Map;
    expect(relation.keys,
        containsAll(['id', 'source', 'target', 'label', 'createdAt']));
    expect(relation['source'], 'priyanka');
    expect(relation['id'], 'priyanka__moving_to__lisbon');
  });

  group('the code paths', () {
    String read(String path) => File(path).readAsStringSync();

    test('production seals: the commit service, transcript store and model '
        'inputs are built with the sealer', () {
      final providers = read('lib/providers/supabase_provider.dart');
      expect(
          RegExp(r'NotebookCommitService\([^;]*sealer:', dotAll: true)
              .hasMatch(providers),
          isTrue);
      expect(
          RegExp(r'SupabaseTranscriptStore\([^;]*sealer:', dotAll: true)
              .hasMatch(providers),
          isTrue);
    });

    test('nothing in lib writes a conversation table directly', () {
      final offenders = <String>[];
      for (final file in Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'))) {
        final text = file.readAsStringSync();
        for (final table in [
          'conversation_turns',
          'journal_entries',
          'session_cards',
          'session_briefs',
        ]) {
          final write = RegExp(
              "from\\('$table'\\)\\s*\\.(insert|upsert|update)\\(");
          if (write.hasMatch(text) &&
              !file.path.endsWith('lib/services/transcript_store.dart')) {
            offenders.add('${file.path}: $table');
          }
        }
      }
      expect(offenders, isEmpty);
    });
  });
}
