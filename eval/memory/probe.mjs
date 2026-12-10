// Probe phase for one scenario: restore its snapshot into a fresh user, embed
// the entities, ask retrieve-memory every probe, and read the session brief.
// Scope `user` (the default) is the live recall tool's path: the server reads
// the user's merged memory across every notebook (handler.ts, select.ts).
// Scope `notebook` is the older path that searches one graph the client sends;
// it only makes sense for a single-notebook (version 1) snapshot.
// Retrieval is local (gte-small) and free; the brief's text call is Gemini and
// is budgeted by the caller, its TTS call answered by a stub (audio is not
// scored, and TTS quota is separate).
import { createSupabaseAuthorizer } from '../../infra/lambda/supabase-authorizer/core.mjs';
import { createSessionBriefHandler } from '../../infra/lambda/close-session/brief.mjs';
import { gatewayInvoke } from '../privacy/probes/lambdas.mjs';
import { restoreSnapshot, restoreUserSnapshot } from './snapshot.mjs';
import { withUser } from './stack.mjs';
import { backgroundRows, isBackground } from './background.mjs';

export const RETRIEVE_K = 8;
export const SCOPES = Object.freeze(['user', 'notebook']);

/** The retrieve-memory request body for a probe, per scope. */
export function retrieveRequest({ scope, notebookId, query, state }) {
  if (scope === 'user') return { scope: 'user', notebookId, query };
  if (scope === 'notebook') {
    return { scope: 'notebook', notebookId, query, limit: RETRIEVE_K,
      state: { entities: state.entities, relations: state.relations, entries: state.entries } };
  }
  throw new Error(`unknown retrieval scope: ${scope}`);
}

/**
 * The memory user scope searches, shaped for retrievedItems: entities and
 * active relations from get_user_graph (what the server ranks), plus
 * relations a session notebook superseded and no notebook holds active (the
 * history scored for sequence preservation).
 */
export function userState(userGraph, notebookStates) {
  const entities = Object.fromEntries((userGraph.entities ?? []).map((e) =>
    [e.id, { id: e.id, name: e.name, type: e.type, description: e.description ?? '' }]));
  const relations = Object.fromEntries((userGraph.relations ?? []).map((r) =>
    [r.id, { id: r.id, source: r.source, target: r.target, label: r.label }]));
  for (const nb of notebookStates) {
    for (const r of Object.values(nb.relations ?? {})) {
      if (r.supersededAt && !relations[r.id]) relations[r.id] = r;
    }
  }
  return { entities, relations, entries: [] };
}

// retrieve-memory returns one ranked list of entity ids and a context string;
// it does not say which path (lexical, semantic, graph expansion) found each
// item, so every item is reported as `combined` rather than guessed.
export function retrievedItems(state, entityIds) {
  const entities = state.entities ?? {};
  const relations = Object.values(state.relations ?? {});
  const nameOf = (id) => entities[id]?.name ?? id;
  const linesFor = (id, superseded) => relations
    .filter((r) => Boolean(r.supersededAt) === superseded && (r.source === id || r.target === id))
    .map((r) => `${nameOf(r.source)} ${r.label} ${nameOf(r.target)}`);
  return entityIds.filter((id) => entities[id]).map((id) => {
    const text = [entities[id].description ?? '', ...linesFor(id, false)].filter(Boolean).join('\n');
    // Superseded relations: what the graph remembers as earlier, kept apart
    // from current text (scored only for sequence preservation).
    const history = linesFor(id, true).join('\n');
    return { name: entities[id].name, text, history, path: 'combined', background: isBackground(id) };
  });
}

export function briefText(brief) {
  if (!brief) return null;
  const out = [];
  const walk = (v) => {
    if (typeof v === 'string') out.push(v);
    else if (Array.isArray(v)) v.forEach(walk);
    else if (v && typeof v === 'object') Object.values(v).forEach(walk);
  };
  walk(brief);
  return out.join('\n');
}

// One second of silence: the brief handler saves whatever audio it gets.
function ttsStub() {
  return new Response(JSON.stringify({
    candidates: [{ content: { parts: [{ inlineData: { mimeType: 'audio/L16;rate=24000', data: 'AAAAAA==' } }] } }],
  }), { status: 200, headers: { 'content-type': 'application/json' } });
}

/** Writes the session brief the app would get at close, through the real handler. */
export async function runBrief({ stack, user, notebookId, geminiKey, fetchImpl }) {
  const briefFetch = async (url, init) => (String(url).includes('-tts:') ? ttsStub() : fetchImpl(url, init));
  const deps = { supabaseUrl: stack.url, publishableKey: stack.anonKey, fetchImpl: briefFetch,
    getPermanentCredential: async () => geminiKey };
  await fetchImpl.pace?.();
  const response = await gatewayInvoke({
    authorize: createSupabaseAuthorizer(deps),
    handler: createSessionBriefHandler({ ...deps, sleep: async () => {}, log: () => {} }),
    event: { headers: { authorization: `Bearer ${user.token}` }, pathParameters: { notebookId }, requestContext: {}, body: '{}' },
  });
  const stop = fetchImpl.stopReason?.();
  if (stop) throw stop;
  const status = JSON.parse(response.body || '{}');
  if (response.statusCode !== 200 || status.status !== 'ready') {
    return { brief: null, outcome: `${response.statusCode} ${status.status ?? status.code ?? ''}`.trim() };
  }
  const rows = await stack.call(`/rest/v1/session_briefs?select=brief&user_id=eq.${user.id}`);
  return { brief: rows[0]?.brief ?? null, outcome: 'ready' };
}

// A 5xx may be a cold gte-small load hitting the edge runtime's CPU limit.
// On success the handler persists one batch and re-enqueues the rest. Wait for
// a response confirming completion, since retrieval can run in the meantime.
export async function embedNotebook({ url, secret, notebookId, fetchImpl = fetch,
  sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms)) }) {
  const deadline = AbortSignal.timeout(180_000);
  let consecutiveFailures = 0;
  while (!deadline.aborted) {
    const response = await fetchImpl(`${url}/functions/v1/embed-entities`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', 'x-internal-secret': secret },
      body: JSON.stringify({ notebookId }),
      signal: deadline,
    });
    const body = await response.json().catch(() => ({}));
    if (response.ok && body.ok === true) {
      if (!Number.isInteger(body.remaining) || body.remaining < 0) {
        throw new Error('embed-entities → missing or invalid remaining count');
      }
      if (body.remaining === 0) return body;
      consecutiveFailures = 0;
      await sleep(1000);
      continue;
    }
    consecutiveFailures += 1;
    if (response.status < 500 || consecutiveFailures >= 6) {
      throw new Error(`embed-entities → ${response.status} ${body.stage ?? ''}`.trim());
    }
    await sleep(2000 * consecutiveFailures);
  }
  throw new Error('embed-entities → timed out waiting for all embedding batches');
}

/** Returns {results, leftover}: leftover lists a test user whose delete failed after retries. */
export async function probeScenario({ snapshot, scenario, stack, embedSecret, brief, scope = 'user' }) {
  if (!SCOPES.includes(scope)) throw new Error(`unknown retrieval scope: ${scope}`);
  const { value: results, leftover } = await withUser(stack, async (user) => {
    const restored = snapshot.version === 2
      ? await restoreUserSnapshot({ ...stack.admin, userId: user.id, snapshot })
      : { notebookIds: [(await restoreSnapshot({ ...stack.admin, userId: user.id, snapshot })).notebookId] };
    const { notebookIds } = restored;
    if (scope === 'notebook' && notebookIds.length > 1) {
      throw new Error('notebook scope searches one notebook; this snapshot has one notebook per session (use scope user)');
    }
    // The open conversation is the latest session: its notebook is the one
    // the app closes for the brief and passes as notebookId to recall.
    const current = notebookIds.at(-1);
    // The brief is written from the scenario alone, before the background is
    // added: it is scored for what the conversation left behind.
    const briefResult = typeof brief === 'function' ? await brief({ user, notebookId: current }) : brief ?? null;
    // ~50 unrelated background entities, so retrieval ranks among distractors.
    // User scope: an earlier notebook of their own, as older conversations
    // would be. Notebook scope: inside the one notebook it searches.
    const backgroundNotebook = scope === 'user'
      ? (await stack.call('/rest/v1/notebooks', {
        method: 'POST',
        headers: { ...stack.admin.adminHeaders, prefer: 'return=representation' },
        body: { user_id: user.id, title: 'memory eval: background', started_at: '2026-10-01T09:00:00+00:00' },
      }))[0].id
      : current;
    const rows = backgroundRows({ userId: user.id, notebookId: backgroundNotebook });
    await stack.call('/rest/v1/entities', { method: 'POST', body: rows.entities });
    await stack.call('/rest/v1/relations', { method: 'POST', body: rows.relations });
    for (const notebookId of new Set([...notebookIds, backgroundNotebook])) {
      await embedNotebook({ url: stack.url, secret: embedSecret, notebookId });
    }

    const userHeaders = { apikey: stack.anonKey, authorization: `Bearer ${user.token}`, 'content-type': 'application/json' };
    const rpc = async (fn, body) => {
      const response = await fetch(`${stack.url}/rest/v1/rpc/${fn}`, { method: 'POST', headers: userHeaders, body: JSON.stringify(body) });
      if (!response.ok) throw new Error(`${fn} → ${response.status}`);
      return response.json();
    };
    const notebookStates = [];
    for (const id of notebookIds) notebookStates.push((await rpc('get_notebook_snapshot', { p_notebook_id: id })).state ?? {});
    let state;
    let notebookSize;
    if (scope === 'user') {
      const graph = await rpc('get_user_graph', { p_types: null, p_limit: 2000 });
      state = userState(graph, notebookStates);
      notebookSize = Number(graph.entityCount ?? Object.keys(state.entities).length);
    } else {
      state = notebookStates[0];
      notebookSize = Object.keys(state.entities ?? {}).length;
    }
    // What extraction produced: the scenario's own entities, not the background.
    const extracted = snapshot.version === 2
      ? [...new Set(snapshot.sessions.flatMap((s) => s.tables.entities.map((e) => e.name)))]
      : snapshot.tables.entities.map((e) => e.name);
    const results = [];
    for (const [probeIndex, probe] of scenario.probes.entries()) {
      const response = await fetch(`${stack.url}/functions/v1/retrieve-memory`, {
        method: 'POST',
        headers: userHeaders,
        body: JSON.stringify(retrieveRequest({ scope, notebookId: current, query: probe.ask, state })),
        signal: AbortSignal.timeout(60_000),
      });
      const body = await response.json().catch(() => ({}));
      if (!response.ok) throw new Error(`retrieve-memory → ${response.status} ${body.error ?? ''}`);
      results.push({
        scenario: scenario.id,
        probeIndex,
        scope,
        retrieved: retrievedItems(state, (body.entityIds ?? []).slice(0, RETRIEVE_K)),
        context: body.context ?? '',
        quotes: (body.quotes ?? []).length,
        brief: briefResult?.brief ? { text: briefText(briefResult.brief) } : null,
        briefOutcome: briefResult?.outcome ?? 'not_run',
        extracted,
        notebookSize,
        notebooks: notebookIds.length,
      });
    }
    return results;
  });
  return { results, leftover };
}
