import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'retrieve_memory_service.dart';

/// Mem0 recall inside the live memory tool is off unless built with
/// --dart-define=MEM0_RECALL_ENABLED=true.
const bool mem0RecallEnabled = bool.fromEnvironment('MEM0_RECALL_ENABLED');

/// Past this the Mem0 side is dropped and the facts answer alone.
const Duration mem0SearchTimeout = Duration(milliseconds: 3500);

/// Calls the runtime's POST /v1/memory/search. The query must already be
/// pseudonymized; the reply is still pseudonymized. Every failure (no
/// session, non-200, bad body, timeout) comes back as an empty string.
class Mem0MemoryService {
  Mem0MemoryService({
    required String baseUrl,
    required Future<String?> Function() accessTokenProvider,
    http.Client? client,
    this.timeout = mem0SearchTimeout,
  })  : _baseUrl = baseUrl.replaceFirst(RegExp(r'/$'), ''),
        _accessTokenProvider = accessTokenProvider,
        _client = client ?? http.Client();

  final String _baseUrl;
  final Future<String?> Function() _accessTokenProvider;
  final http.Client _client;
  final Duration timeout;

  Future<String> search(String query) async {
    if (_baseUrl.isEmpty || query.trim().length < 2) return '';
    try {
      return await _search(query).timeout(timeout);
    } catch (_) {
      return '';
    }
  }

  Future<String> _search(String query) async {
    final token = await _accessTokenProvider();
    if (token == null || token.isEmpty) return '';
    final response = await _client.post(
      Uri.parse('$_baseUrl/v1/memory/search'),
      headers: {
        'authorization': 'Bearer $token',
        'content-type': 'application/json',
      },
      body: jsonEncode({'query': query}),
    );
    if (response.statusCode != 200) return '';
    final body = jsonDecode(response.body);
    final context = body is Map ? body['context'] : null;
    return context is String ? context : '';
  }
}

/// The `## Facts` section of a retrieve-memory context, or ''.
String factsSection(String context) {
  final at = context.indexOf('## Facts');
  return at < 0 ? '' : context.substring(at).split('\n## ').first;
}

/// The live memory tool's recall. With [enabled] off it is exactly one
/// retrieve-memory call. With it on, Mem0 and retrieve-memory run in
/// parallel: Mem0's memories (names restored) then the facts section, with
/// retrieve-memory's quotes. A side that failed or timed out is left out.
Future<MemoryRetrieval> recallMemory({
  required String query,
  required Future<MemoryRetrieval> Function() retrieve,
  Future<String> Function(String query)? searchMem0,
  Future<String> Function(String text)? dehydrate,
  Future<String> Function(String text)? rehydrate,
  bool enabled = mem0RecallEnabled,
}) async {
  if (!enabled || searchMem0 == null) return retrieve();
  Future<String> mem0() async {
    try {
      final asked = dehydrate == null ? query : await dehydrate(query);
      final found = await searchMem0(asked);
      if (found.trim().isEmpty) return '';
      return rehydrate == null ? found : await rehydrate(found);
    } catch (_) {
      return '';
    }
  }

  final results = await Future.wait<Object>([mem0(), retrieve()]);
  final memories = (results[0] as String).trim();
  final retrieval = results[1] as MemoryRetrieval;
  if (memories.isEmpty) return retrieval;
  final facts = factsSection(retrieval.context);
  return MemoryRetrieval(
    context: [memories, if (facts.isNotEmpty) facts].join('\n'),
    entityIds: retrieval.entityIds,
    quotes: retrieval.quotes,
  );
}
