import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../logic/slugify.dart';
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

  /// GET /v1/memory/export: every Mem0 memory of the signed-in user, with
  /// names restored by [rehydrate] (the notes hold stand-ins). Throws on any
  /// failure, so the export can say the memories are missing.
  Future<List<Map<String, dynamic>>> exportAll({
    Future<String> Function(String text)? rehydrate,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    if (_baseUrl.isEmpty) throw StateError('Mem0 export is not configured');
    final token = await _accessTokenProvider();
    if (token == null || token.isEmpty) throw StateError('Not signed in');
    final response = await _client.get(
      Uri.parse('$_baseUrl/v1/memory/export'),
      headers: {'authorization': 'Bearer $token'},
    ).timeout(timeout);
    if (response.statusCode != 200) {
      throw StateError('Mem0 export answered ${response.statusCode}');
    }
    final body = jsonDecode(response.body);
    final memories = body is Map ? body['memories'] : null;
    if (memories is! List) throw StateError('Mem0 export malformed');
    return [
      for (final m in memories)
        if (m is Map)
          {
            'id': m['id'],
            'memory': rehydrate == null || m['memory'] is! String
                ? m['memory']
                : await rehydrate(m['memory'] as String),
            'metadata': m['metadata'] is Map ? m['metadata'] : const {},
          },
    ];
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

/// Skips Mem0 for a while after it has timed out twice in a row, so a slow
/// Mem0 does not cost every memory lookup its full budget (the graph's recall
/// still answers). One per app run (`mem0BreakerProvider`).
class Mem0CircuitBreaker {
  Mem0CircuitBreaker({
    this.threshold = 2,
    this.openFor = const Duration(seconds: 60),
    DateTime Function()? clock,
  }) : _now = clock ?? DateTime.now;

  final int threshold;
  final Duration openFor;
  final DateTime Function() _now;
  int _timeouts = 0;
  DateTime? _openUntil;

  /// False while open.
  bool get allows {
    final until = _openUntil;
    if (until == null) return true;
    if (_now().isBefore(until)) return false;
    _openUntil = null;
    _timeouts = 0;
    return true;
  }

  void recordTimeout() {
    _timeouts++;
    if (_timeouts >= threshold) _openUntil = _now().add(openFor);
  }

  void recordSuccess() => _timeouts = 0;
}

/// Whether `mem0_recall_status()` says Mem0 recall is paused for this user:
/// an erasure of their Mem0 store reached its attempt cap, so recall stays
/// off until it is fixed by hand. Anything unexpected reads as not paused.
bool mem0RecallPausedFrom(Object? status) =>
    status is Map && status['paused'] == true;

/// The `## Facts` section of a retrieve-memory context, or ''.
String factsSection(String context) {
  final at = context.indexOf('## Facts');
  return at < 0 ? '' : context.substring(at).split('\n## ').first;
}

/// True when [text] names one of [slugs]: any run of one to four words whose
/// slug is in the set ("Dana Whitfield" → `dana-whitfield`, "Dana" → `dana`).
bool mentionsAnySlug(String text, Set<String> slugs) {
  if (slugs.isEmpty) return false;
  final words = text
      .split(RegExp(r"[^\p{L}\p{M}\p{N}'’-]+", unicode: true))
      .where((w) => w.isNotEmpty)
      .toList(growable: false);
  for (var i = 0; i < words.length; i++) {
    for (var n = 1; n <= 4 && i + n <= words.length; n++) {
      final piece = words.sublist(i, i + n).join(' ');
      if (!RegExp(r'[\p{L}\p{N}]', unicode: true).hasMatch(piece)) continue;
      if (slugs.contains(slugify(piece))) return true;
    }
  }
  return false;
}

/// Mem0's memories (names restored) under the phone's rules, the same ones
/// the graph's recall and the earlier-session view follow (PR #61/#62): a
/// line that names a removed, suppressed or forgotten-this-run id is dropped
/// whole, and every other line goes through the forgotten-list redactor.
/// When that leaves no memory line, the result is empty.
/// The search route has already run the database's redaction over the
/// pseudonymized lines; this is the check after real names are back.
String screenMem0Memories(
  String memories, {
  String Function(String text)? redact,
  Set<String> blocked = const {},
}) {
  final out = <String>[];
  var dropped = false;
  for (final line in memories.split('\n')) {
    if (line.trim().isEmpty) continue;
    if (mentionsAnySlug(line, blocked)) {
      dropped = true;
      continue;
    }
    out.add(redact == null ? line : redact(line));
  }
  // Every memory gone: no bare "## Memory" heading.
  if (dropped && !out.any((line) => line.startsWith('- '))) return '';
  return out.join('\n');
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
  String Function(String text)? redact,
  Set<String> Function()? blocked,
  Mem0CircuitBreaker? breaker,
  Duration timeout = mem0SearchTimeout,
  bool enabled = mem0RecallEnabled,
}) async {
  if (!enabled || searchMem0 == null) return retrieve();
  if (breaker != null && !breaker.allows) return retrieve();
  Future<String> mem0Side() async {
    final asked = dehydrate == null ? query : await dehydrate(query);
    final found = await searchMem0(asked);
    if (found.trim().isEmpty) return '';
    final named = rehydrate == null ? found : await rehydrate(found);
    // Read the rules after the wait: a Forget or Remove made meanwhile counts.
    return screenMem0Memories(named,
        redact: redact, blocked: blocked?.call() ?? const {});
  }

  // The whole Mem0 side (name swap, search, names back) shares one budget,
  // so a slow swap can't hold up the live tool's answer.
  Future<String> mem0() async {
    try {
      final out = await mem0Side().timeout(timeout);
      breaker?.recordSuccess();
      return out;
    } on TimeoutException {
      breaker?.recordTimeout();
      return '';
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
