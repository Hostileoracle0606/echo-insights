// LongMemEval through the iOS app's own memory code (not the web client), for a fair
// comparison with Mem0 and Graphiti. Per question: a throwaway user; per session a new
// notebook (one per conversation, as the app does) and, per user line, the steps
// JournalNotifier runs for a turn, in its order and with its classes:
//   retrieveResult (notebook scope) → ExtractGraphService.extract (granular, spokenAt =
//   the session's real date) → prepareTurnCommit (merge) → commitNotebook →
//   recordFacts(factRecords). Then embed, and the live recall call (user scope, v2 or v3
//   by --dart-define=MEMORY_QUERY_ROUTING_ENABLED) saves memoryToolResult, the exact
//   reply the model gets. eval/longmemeval/answer-contexts.ts answers and scores it.
//
// LME_RECALL=mem0 instead recalls from Mem0 (eval/ios/server.ts --mem0), written beside the graph from the
// same extraction requests: the question is pseudonymized on the device first and the reply swapped back,
// as the app does for every model-bound call.
//
// Skipped unless LME_ITEMS is set. Needs local Supabase with functions served and
// eval/ios/server.ts running; see eval/ios/README.md.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:lumen/logic/fact_records.dart';
import 'package:lumen/logic/turn_commit.dart';
import 'package:lumen/logic/turn_state.dart' hide CommitCommitted;
import 'package:lumen/models/journal_state.dart';
import 'package:lumen/providers/journal_provider.dart' show extractorVersion;
import 'package:lumen/services/extract_graph_service.dart';
import 'package:lumen/services/memory_fact_service.dart';
import 'package:lumen/services/notebook_commit_service.dart';
import 'package:lumen/services/retrieve_memory_service.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show SupabaseClient;

import '../support/pseudonyms.dart';

final _env = Platform.environment;
final _server = _env['LME_SERVER'] ?? 'http://127.0.0.1:8787';

/// "2023/05/20 (Sat) 02:21" → that local time.
DateTime sessionDate(String raw) {
  final m =
      RegExp(r'^(\d{4})/(\d{2})/(\d{2})\D+(\d{2}):(\d{2})').firstMatch(raw)!;
  int g(int i) => int.parse(m.group(i)!);
  return DateTime(g(1), g(2), g(3), g(4), g(5));
}

Future<Map<String, dynamic>> _post(String path, [Object? body]) async {
  final r = await http.post(Uri.parse('$_server$path'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode(body ?? {}));
  if (r.statusCode != 200) {
    throw StateError('$path → ${r.statusCode} ${r.body}');
  }
  return jsonDecode(r.body) as Map<String, dynamic>;
}

void main() {
  test('sessionDate reads LongMemEval dates', () {
    expect(sessionDate('2023/05/20 (Sat) 02:21'), DateTime(2023, 5, 20, 2, 21));
  });

  final items = _env['LME_ITEMS'];
  test('LongMemEval through the iOS memory pipeline', () async {
    final questions = (jsonDecode(File(items!).readAsStringSync()) as List)
        .cast<Map<String, dynamic>>();
    final useMem0 = _env['LME_RECALL'] == 'mem0';
    // LME_TOTALS=1: with Mem0, also return the event log's computed fact values.
    final useTotals = useMem0 && _env['LME_TOTALS'] == '1';
    final system = useMem0
        ? (useTotals ? 'ios-mem0-totals' : 'ios-mem0')
        : memoryQueryRoutingEnabled
            ? 'ios-v3'
            : 'ios-v2';
    // Results are saved after every question, so a stopped run resumes where it left off
    // (questions already in LME_OUT are skipped). LME_CONCURRENCY runs that many at once.
    final out = File(_env['LME_OUT'] ?? 'ios-contexts.json');
    final saved = out.existsSync()
        ? jsonDecode(out.readAsStringSync()) as Map<String, dynamic>
        : <String, dynamic>{};
    final replies = Map<String, Object>.from(saved[system] as Map? ?? {});
    final trace = [
      for (final t in saved['$system-trace'] as List? ?? const [])
        Map<String, dynamic>.from(t as Map)
    ];
    void save() {
      saved[system] = replies;
      saved['$system-trace'] = trace;
      out.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(saved));
    }

    Future<void> runOne(Map<String, dynamic> q) async {
      final user = await _post('/eval/user');
      final token = user['token'] as String;
      final client = SupabaseClient(
          _env['SUPABASE_URL']!, _env['SUPABASE_ANON_KEY']!,
          accessToken: () async => token);
      final pseudonyms = testPseudonyms(owner: user['id'] as String);
      final extract = ExtractGraphService(
          baseUrl: _server,
          accessTokenProvider: () async => token,
          pseudonyms: pseudonyms);
      final commits = NotebookCommitService(client);
      final facts = MemoryFactService(client);
      final retrieve = RetrieveMemoryService(client);
      final lost = <String>[];
      var factCount = 0;
      String? lastNotebook;
      try {
        final sessions = (q['sessions'] as List).cast<Map<String, dynamic>>();
        for (final (s, session) in sessions.indexed) {
          final started = sessionDate(session['date'] as String);
          final nb = await client
              .from('notebooks')
              .insert({
                'user_id': user['id'],
                'title': 'lme ${q['questionId']} s${s + 1}',
                'started_at': started.toUtc().toIso8601String(),
              })
              .select('id')
              .single();
          final notebookId = nb['id'] as String;
          lastNotebook = notebookId;
          var state = JournalState.empty();
          var revision = 0;
          final said = <({Speaker role, String text})>[];
          for (final (t, text)
              in (session['turns'] as List).cast<String>().indexed) {
            final turnId = '${q['questionId']}-s${s + 1}-t${t + 1}';
            final spokenAt = started.add(Duration(minutes: t));
            try {
              final retrieval = await retrieve.retrieveResult(
                  query: text,
                  notebookId: notebookId,
                  state: state,
                  // A stuck local function must not stall the run; times out to empty memory.
                  timeout: const Duration(seconds: 30));
              final patch = await extract.extract(
                  notebookId: notebookId,
                  turnId: turnId,
                  extractorVersion: extractorVersion,
                  text: text,
                  state: state,
                  mode: 'granular',
                  recentConversation: List.of(said),
                  retrievedEntityIds: retrieval.entityIds,
                  spokenAt: spokenAt);
              final turn = FinalizedTurn(
                  turnId: turnId,
                  sessionId: 'lme',
                  notebookId: notebookId,
                  speaker: Speaker.user,
                  transcript: text,
                  transcriptVersion: 0,
                  transcriptHash: '$turnId#0',
                  extractorVersion: extractorVersion,
                  generation: 0,
                  commitRequestId: NotebookCommitService.newRequestId(),
                  stage: DurableStage.extracted,
                  finalizedAt: spokenAt.toUtc().toIso8601String());
              final prepared = prepareTurnCommit(
                  state: state,
                  turn: turn,
                  patch: patch,
                  expectedRevision: revision);
              final outcome = await commits.commitNotebook(
                  notebookId: notebookId,
                  expectedRevision: revision,
                  requestId: turn.commitRequestId,
                  change: prepared.prepared.change);
              if (outcome is! CommitCommitted) {
                lost.add('$turnId commit ${outcome.runtimeType}');
              } else {
                revision = outcome.revision;
                // The app keeps its merged state; the server snapshot is the same graph with real entry ids.
                state =
                    (await commits.getNotebookSnapshot(notebookId))?.state ??
                        prepared.next;
                final rows = factRecords(patch,
                    state: state,
                    suppressed: outcome.suppressedIds.toSet());
                if (rows.isNotEmpty && outcome.entryId != null) {
                  await facts.recordFacts(
                      notebookId: notebookId,
                      entryId: outcome.entryId!,
                      facts: rows);
                  factCount += rows.length;
                }
              }
            } catch (e) {
              lost.add('$turnId $e');
            }
            said.add((role: Speaker.user, text: text));
          }
          try {
            await _post('/eval/embed', {'notebookId': notebookId});
          } catch (e) {
            lost.add('s${s + 1} embed $e');
          }
        }
        if (useMem0) {
          final asked =
              (await pseudonyms.dehydrate(q['question'] as String)).text;
          final r = await http.post(Uri.parse('$_server/v1/memory/search'),
              headers: {
                'authorization': 'Bearer $token',
                'content-type': 'application/json'
              },
              body: jsonEncode({'query': asked}));
          final body = r.statusCode == 200
              ? jsonDecode(r.body) as Map<String, dynamic>
              : {'context': ''};
          // The event log's computed values (last total + changes after it) from Lumen's facts,
          // asked in parallel by the memory tool and added under Mem0's memories.
          final totals = useTotals
              ? await retrieve.retrieveResult(
                  query: q['question'] as String,
                  notebookId: lastNotebook!,
                  scope: RetrievalScope.user,
                  timeout: const Duration(seconds: 30))
              : null;
          final factsAt = totals?.context.indexOf('## Facts') ?? -1;
          final factsSection = factsAt < 0
              ? ''
              : totals!.context.substring(factsAt).split('\n## ').first;
          final mem0Context = await pseudonyms
              .rehydrateModelOutput(body['context'] as String? ?? '');
          replies[q['questionId'] as String] = {
            'context': [mem0Context, if (factsSection.isNotEmpty) factsSection]
                .where((c) => c.isNotEmpty)
                .join('\n'),
            'quotes': const [],
          };
        } else {
          final recall = await retrieve.retrieveResult(
              query: q['question'] as String,
              question: q['question'] as String,
              notebookId: lastNotebook!,
              scope: RetrievalScope.user,
              timeout: const Duration(seconds: 30));
          replies[q['questionId'] as String] = memoryToolResult(recall);
        }
      } finally {
        await http.delete(Uri.parse('$_server/eval/user/${user['id']}'));
        client.dispose();
      }
      trace.add({
        'questionId': q['questionId'],
        'factsSaved': factCount,
        'lostTurns': lost
      });
      save();
      // ignore: avoid_print
      print(
          '$system ${q['questionId']}: facts $factCount, lost ${lost.length}');
    }

    final todo = [
      for (final q in questions)
        if (!replies.containsKey(q['questionId'])) q
    ];
    final width = int.tryParse(_env['LME_CONCURRENCY'] ?? '') ?? 1;
    var next = 0;
    await Future.wait([
      for (var w = 0; w < width; w++)
        () async {
          while (next < todo.length) {
            await runOne(todo[next++]);
          }
        }()
    ]);
  },
      skip: items == null ? 'set LME_ITEMS to run' : false,
      timeout: Timeout.none);
}
