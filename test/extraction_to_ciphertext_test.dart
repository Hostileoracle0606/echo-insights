// LM-94 end to end on the host: a turn is redacted and swapped on the phone,
// the runtime answers with a patch, the phone merges it, seals it and stores
// ciphertext. Fakes: the runtime (an http mock), the key manager (the real
// logic, small KDF) and the ciphertext store. No simulator, no device, no
// real model, no real Supabase.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lumen/logic/forget_redaction.dart';
import 'package:lumen/logic/merge.dart';
import 'package:lumen/logic/apply_turn.dart';
import 'package:lumen/models/journal_state.dart';
import 'package:lumen/services/extract_graph_service.dart';
import 'package:lumen/services/notebook_commit_service.dart';

import 'support/pseudonyms.dart';
import 'support/sealed_phone.dart';

void main() {
  test('extract, merge, seal and commit: the runtime sees swapped, redacted '
      'text; the store sees ciphertext', () async {
    final phone = await SealedPhone.create();
    final forgotten = ForgetRedactor()..add('dana-whit', ['Dana Whit']);
    final requests = <http.Request>[];
    final service = ExtractGraphService(
      baseUrl: 'https://runtime.example.com',
      accessTokenProvider: () async => 'signed-user-token',
      pseudonyms: testPseudonyms(),
      forgotten: forgotten,
      client: MockClient((request) async {
        requests.add(request);
        return http.Response(
          jsonEncode({
            'patch': {
              'entities': [
                {'name': 'Zebulon Quartz', 'type': 'person'},
                {'name': 'Fernhill Market', 'type': 'place'},
                // The model names the forgotten person anyway.
                {'name': 'Dana Whit', 'type': 'person'},
              ],
              'relations': [
                {'source': 'Zebulon Quartz', 'target': 'Fernhill Market', 'label': 'works_at'},
                {'source': 'Zebulon Quartz', 'target': 'Dana Whit', 'label': 'knows'},
              ],
              'supersedes': <dynamic>[],
            },
          }),
          200,
        );
      }),
    );

    const text = 'Zebulon Quartz works at Fernhill Market with Dana Whit.';
    final patch = await service.extract(
      notebookId: notebookId,
      turnId: 'turn-1',
      extractorVersion: 'gemini/extract_graph/v2',
      text: text,
      state: JournalState.empty(),
      mode: 'granular',
      maxRetries: 0,
    );

    // What the runtime was sent: version 3, and no forgotten name.
    expect(requests, hasLength(1));
    final sent = jsonDecode(requests.single.body) as Map<String, dynamic>;
    expect(sent['version'], 3);
    expect(requests.single.body, isNot(contains('Dana')));
    expect(sent['text'], contains('someone'));

    // Merge on the phone, with the forgotten list.
    final merged = merge(JournalState.empty(), text, patch,
        rules: SuppressionRules(forgotten: forgotten));
    expect(merged.next.entities.values.map((e) => e.name),
        unorderedEquals(['Zebulon Quartz', 'Fernhill Market']),
        reason: 'the model named her; the merge drops her');
    expect(merged.next.relations, hasLength(1));
    // The merge skips her before the rules run, and with her the relation.
    expect(merged.suppressedIds, isEmpty);

    final outcome = await phone.commit(merged.change);
    expect(outcome, isA<CommitCommitted>());

    // What the store holds: the forgotten name nowhere; the entry's words only
    // as ciphertext (memory entities and relations are readable, MVP).
    final everything =
        '${phone.server.bodies.join()}${jsonEncode(phone.server.tables)}';
    expect(everything, isNot(contains('Dana')));
    expect(jsonEncode(phone.server.tables['journal_entries']),
        isNot(contains('Zebulon')));
    expect(jsonEncode(phone.server.tables['entities']), contains('Zebulon'));
    final snapshot = (await phone.service.getNotebookSnapshot(notebookId))!;
    expect(snapshot.state.entities.values.map((e) => e.name),
        unorderedEquals(['Zebulon Quartz', 'Fernhill Market']));
  });
}
