// LM-94: the card and the brief are written from what the notebook's
// ciphertext rows open to on the phone, not from plaintext columns.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lumen/logic/merge.dart';
import 'package:lumen/models/entity.dart';
import 'package:lumen/models/graph_patch.dart';
import 'package:lumen/models/journal_state.dart';
import 'package:lumen/services/model_inputs.dart';
import 'package:lumen/services/notebook_commit_service.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'support/sealed_phone.dart';

void main() {
  late SealedPhone phone;
  late List<String> paths;
  late SupabaseClient client;

  setUp(() async {
    phone = await SealedPhone.create();
    paths = [];
    // The plaintext tables the inputs still read: the revision, the turns and
    // the stored brief. Nothing here holds an entity or a follow-up.
    client = SupabaseClient(
      'https://example.supabase.co',
      'anon-key',
      authOptions: const AuthClientOptions(autoRefreshToken: false),
      httpClient: MockClient((request) async {
        paths.add(request.url.path);
        Object body;
        switch (request.url.path) {
          case '/rest/v1/notebooks':
            body = {'revision': 4};
          case '/rest/v1/conversation_turns':
            body = [
              {
                'speaker': 'user',
                'text': 'I saw Zebulon Quartz.',
                'spoken_at': '2026-12-14T09:00:00Z',
                'context_text': null,
              },
            ];
          case '/rest/v1/session_briefs':
            body = {
              'brief': {'focus': ['the market'], 'openingThread': 'Saturday'},
            };
          case '/rest/v1/user_entities':
            // Readable memory (MVP): the server's merged view of the graph.
            body = [
              {
                'id': 'zebulon-quartz',
                'name': 'Zebulon Quartz',
                'type': 'person',
                'description': null,
                'mentions': 3,
                'notebook_count': 1,
              },
              {
                'id': 'fernhill-market',
                'name': 'Fernhill Market',
                'type': 'place',
                'description': null,
                'mentions': 2,
                'notebook_count': 2,
              },
            ];
          default:
            return http.Response('{"message":"unexpected"}', 404,
                request: request);
        }
        return http.Response(jsonEncode(body), 200,
            request: request, headers: {'content-type': 'application/json'});
      }),
    );
    final merged = merge(
      JournalState.empty(),
      'I met Zebulon Quartz and Fernhill Market.',
      const GraphPatch(
        entities: [
          EntityPatch(
              name: 'Zebulon Quartz',
              type: EntityType.person,
              questions: ['Does Zebulon still sell honey?']),
          EntityPatch(name: 'Fernhill Market', type: EntityType.place),
        ],
        relations: [],
        supersedes: [],
      ),
      followUp: const FollowUpContent(
          question: 'How was the market?', reason: '', targetEntityIds: []),
    );
    final outcome = await phone.commit(merged.change);
    expect(outcome, isA<CommitCommitted>());
  });

  test('the card is written from the opened entities, most mentioned first',
      () async {
    final inputs = SupabaseModelInputs(client, graph: phone.sealer);
    final card = await inputs.card(notebookId);
    expect(card.revision, 4);
    expect(card.candidates.map((e) => e.name),
        unorderedEquals(['Zebulon Quartz', 'Fernhill Market']));
    expect(card.turns.single.text, 'I saw Zebulon Quartz.');
    // Memory is readable again (MVP): new means a single notebook, by the
    // server's merged view.
    expect(card.newEntityIds, {'zebulon-quartz'});
  });

  test('the brief is written from the opened follow-ups and entities', () async {
    final inputs = SupabaseModelInputs(client, graph: phone.sealer);
    final brief = await inputs.brief(notebookId);
    expect(brief.followUps, ['How was the market?']);
    expect(brief.questions.single.name, 'Zebulon Quartz');
    expect(brief.questions.single.questions, ['Does Zebulon still sell honey?']);
    expect(brief.topEntities.map((e) => e.name),
        unorderedEquals(['Zebulon Quartz', 'Fernhill Market']));
    expect(brief.previous?.focus, ['the market']);
    expect(paths.where((p) => p.contains('follow_ups')), isEmpty,
        reason: 'follow-ups are ciphertext and are opened on the phone');
  });
}
