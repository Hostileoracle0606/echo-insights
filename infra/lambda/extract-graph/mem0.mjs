// Mem0 as a second memory, written beside Lumen's graph (shadow) and readable by a recall route, so the
// two can be compared on the same turns (eval/ios). Mem0 keeps each change as its own dated sentence and
// lets the answering model pick, which scored 12/17 on LongMemEval updates against Lumen's 8/17.
//
// Privacy: Mem0 only ever sees what the extractor sees: the app's pseudonymized turn, forget-redacted on
// the phone (LM-94; the backfill route also runs the database's redact_forgotten_text). Its rows are keyed
// by the authorizer's user id.
//
// `memory` is a mem0ai/oss Memory (or anything with its add/search/deleteAll), injected so this file has
// no dependency of its own; createMem0FromConfig builds the real one.

import { bearerAuthorization } from "./core.mjs";
import { installMem0Guard } from "./mem0-guard.mjs";
import { callReadOnly, redactTexts } from "./mem0-redact.mjs";

const MAX_TEXT = 4000;
/** The longest search query (characters); a longer one is refused with 400. */
const MAX_QUERY = 2000;

/** "2023-11-30T09:00:00-05:00" → "2023-11-30"; anything else → today (UTC). */
export function memoryDate(spokenAt, nowMs = Date.now()) {
  const m = typeof spokenAt === "string" ? /^(\d{4}-\d{2}-\d{2})/.exec(spokenAt) : null;
  return m ? m[1] : new Date(nowMs).toISOString().slice(0, 10);
}

const PAGE = 500;
const MAX_LIST = 50000;

/** Every memory of the user, expired ones included (erasure must not skip them). getAll has no paging: grow topK. */
async function listAll(memory, userId) {
  for (let topK = PAGE; ; topK *= 2) {
    const res = await memory.getAll({ filters: { user_id: userId }, topK, showExpired: true });
    const items = Array.isArray(res) ? res : res?.results ?? [];
    if (items.length < topK) return items;
    if (topK >= MAX_LIST) throw new Error("mem0 list exceeds the erasure scan limit");
  }
}

/**
 * Mem0's entity list (names it extracted, e.g. mem0_memories_entities) is a second vector table. Each row is
 * { data: "<name>", entityType, linkedMemoryIds: [memory ids], user_id }. memory.delete(id) already unlinks the
 * id and drops rows left with no links, but only best-effort (errors are swallowed, it lists at most 10000
 * rows), so after our own deletes we sweep again. getEntityStore is private in mem0ai's typings, not at
 * runtime; when a Memory lacks it there is no entity list to clear.
 */
async function entityStoreOf(memory) {
  return typeof memory.getEntityStore === "function" ? memory.getEntityStore() : null;
}

async function listEntityRows(store, userId) {
  for (let topK = PAGE; ; topK *= 2) {
    const res = await store.list({ user_id: userId }, topK);
    const rows = Array.isArray(res) && Array.isArray(res[0]) ? res[0] : res ?? [];
    if (rows.length < topK) return rows;
    if (topK >= MAX_LIST) throw new Error("mem0 entity list exceeds the erasure scan limit");
  }
}

/** Removes every entity row of the user (after forgetUser: nothing of theirs is left to be linked to). */
async function clearEntities(memory, userId) {
  const store = await entityStoreOf(memory);
  if (!store) return 0;
  let removed = 0;
  for (;;) {
    const rows = (await listEntityRows(store, userId)).filter((r) => r?.id);
    if (!rows.length) return removed;
    for (const r of rows) await store.delete(r.id);
    removed += rows.length;
  }
}

/**
 * Removes the user's entity rows that no surviving memory is linked to: every id in linkedMemoryIds is
 * gone (or the row links nothing). A row still linked to a surviving memory stays: that memory legitimately
 * holds the name.
 */
async function sweepOrphanEntities(memory, userId, liveIds) {
  const store = await entityStoreOf(memory);
  if (!store) return 0;
  const live = new Set(liveIds.map(String));
  let removed = 0;
  for (const r of await listEntityRows(store, userId)) {
    const linked = Array.isArray(r?.payload?.linkedMemoryIds) ? r.payload.linkedMemoryIds : [];
    if (r?.id && !linked.some((id) => live.has(String(id)))) {
      await store.delete(r.id);
      removed += 1;
    }
  }
  return removed;
}

/**
 * Deletes the user's memories that satisfy `test`; rescans until a pass finds none; then sweeps the entity
 * list. The sweep runs even when nothing matched, so a retry after a half-finished erasure still cleans up.
 */
async function deleteMatching(memory, userId, test) {
  let deleted = 0;
  for (;;) {
    const all = await listAll(memory, userId);
    const hits = all.filter((m) => m?.id && test(m));
    if (!hits.length) {
      await sweepOrphanEntities(memory, userId, all.map((m) => m?.id).filter(Boolean));
      return deleted;
    }
    for (const m of hits) await memory.delete(m.id);
    deleted += hits.length;
  }
}

export function createMem0Memory({ memory, limit = 8, now = () => Date.now() }) {
  return {
    /**
     * One user turn, dated when it was said. `notebookId` and `entryId` (alias `turnId`) are stored in the
     * memory's metadata so a notebook or entry deletion can find its memories (deleteNotebook).
     */
    async addTurn({ userId, text, spokenAt, notebookId, entryId, turnId }) {
      const content = String(text ?? "").trim().slice(0, MAX_TEXT);
      if (!userId || !content) return;
      const metadata = { date: memoryDate(spokenAt, now()) };
      if (notebookId) metadata.notebookId = String(notebookId);
      const entry = entryId ?? turnId;
      if (entry) {
        metadata.entryId = String(entry);
        // Idempotent per turn: a retried or resumed add finds the turn's memory and adds nothing.
        if (typeof memory.getAll === "function") {
          const res = await memory.getAll({ filters: { user_id: userId, entryId: String(entry) }, topK: 1, showExpired: true });
          const found = Array.isArray(res) ? res : res?.results ?? [];
          if (found.length > 0) return;
        }
      }
      await memory.add([{ role: "user", content }], { userId, metadata });
    },
    /** The memory tool's context: each memory as a dated line (what was compared in eval/longmemeval). */
    async search({ userId, query }) {
      const q = String(query ?? "").trim();
      if (!userId || q.length < 2) return { context: "", quotes: [] };
      const res = await memory.search(q, { filters: { user_id: userId }, limit });
      const hits = Array.isArray(res) ? res : res?.results ?? [];
      const lines = hits
        .filter((h) => typeof h?.memory === "string" && h.memory)
        .map((h) => `- ${h.memory} (said ${h.metadata?.date ?? "?"})`);
      return { context: lines.length ? `## Memory\n${lines.join("\n")}` : "", quotes: [] };
    },
    /** Account deletion / forget-everything: drops every Mem0 memory and entity row for the user. */
    async forgetUser({ userId }) {
      if (!userId) return;
      await memory.deleteAll({ userId });
      await clearEntities(memory, userId);
    },
    /** Entry ids the user already has memories for (backfill uses it to add each entry at most once). */
    async existingEntryIds({ userId }) {
      if (!userId) return new Set();
      const ids = (await listAll(memory, userId)).map((m) => m?.metadata?.entryId).filter(Boolean);
      return new Set(ids.map(String));
    },
    /**
     * Notebook deletion: deletes the user's memories written from that notebook. Memories written before
     * notebookId was stored have no tag and are not found (backfill or forgetUser covers them).
     * Returns the number deleted.
     */
    async deleteNotebook({ userId, notebookId }) {
      if (!userId || !notebookId) return 0;
      return deleteMatching(memory, userId, (m) => m.metadata?.notebookId === String(notebookId));
    },
    /** One entry's memories (same metadata tag). Returns the number deleted. */
    async deleteEntry({ userId, entryId }) {
      if (!userId || !entryId) return 0;
      return deleteMatching(memory, userId, (m) => m.metadata?.entryId === String(entryId));
    },
    /**
     * Forget a person (LM-63): Mem0 rewrites turns into its own sentences, so the name can sit inside any
     * memory. Deletes every memory of the user whose text contains `standIn` (case-insensitive). Callers
     * pass each name or stand-in the person is known by. Returns the number deleted.
     */
    async forgetPerson({ userId, standIn }) {
      const needle = String(standIn ?? "").trim().toLowerCase();
      if (!userId || needle.length < 2) return 0;
      return deleteMatching(memory, userId, (m) => String(m.memory ?? "").toLowerCase().includes(needle));
    },
    /** The user's memories, for the privacy export. */
    async exportUser({ userId }) {
      if (!userId) return [];
      return (await listAll(memory, userId)).map((m) => ({ id: m.id, memory: m.memory, metadata: m.metadata ?? {} }));
    },
  };
}

/**
 * mem0ai's PGVector store runs DDL every time it starts (CREATE EXTENSION, CREATE TABLE IF NOT EXISTS for
 * memory_migrations and the collection). The tables are created by migration 20261220000000 instead, with
 * exactly that DDL, so here the store only connects: the read-only role (mem0_ro, no CREATE on mem0) works,
 * and nothing changes the schema at run time. Patches the class's initializer once per process.
 */
export function installNoDdlInit(PGVector, loadPg = () => import("pg")) {
  PGVector.prototype._doInitialize = async function noDdlInit() {
    const pg = await loadPg();
    const { Client } = pg.default ?? pg;
    const connectionString = String(this.config?.connectionString ?? "").trim();
    if (!connectionString) throw new Error("Mem0 store needs a connection string");
    this.client = new Client({ connectionString, ...(this.config.ssl !== undefined ? { ssl: this.config.ssl } : {}) });
    await this.client.connect();
  };
}

/** The real Mem0 (open source), on Gemini and the project's own Postgres (pgvector). */
export async function createMem0FromConfig({ geminiKey, connectionString, collectionName = "mem0_memories" }) {
  installMem0Guard(); // telemetry off, console guarded: before mem0ai is evaluated
  const { Memory, PGVector } = await import("mem0ai/oss");
  installNoDdlInit(PGVector);
  return new Memory({
    llm: { provider: "gemini", config: { apiKey: geminiKey, model: "gemini-2.5-flash", temperature: 0 } },
    embedder: { provider: "gemini", config: { apiKey: geminiKey, model: "gemini-embedding-001", embeddingDims: 768 } },
    vectorStore: { provider: "pgvector", config: { connectionString, collectionName, embeddingModelDims: 768, dimension: 768 } },
    disableHistory: true,
  });
}

/**
 * POST /v1/memory/search { query } → the user's Mem0 memories for it, as retrieve-memory's v2 reply
 * ({ context, quotes }). Behind the same authorizer as extraction.
 *
 * Removed and forgotten people never come back through it (PR #60's rule, applied to Mem0), checked as
 * the user through the read-only functions in mem0-redact.mjs, fail-closed:
 *  - while a forget or an account erasure of the user's Mem0 store is queued or running
 *    (mem0_recall_blocked), the reply is empty: the notes may still hold the person;
 *  - every returned line goes through redact_suppressed_text (removed and forgotten names → "someone").
 *    Mem0 notes hold stand-ins, which the database cannot match; the phone redacts again after it
 *    restores real names (mem0_memory_service.dart). This catches a name that reached Mem0 unswapped.
 * Any failure of either check answers 503 (the app then uses the graph's recall alone).
 */
export function createMem0SearchHandler({ mem0, authorizedUserId, supabaseUrl, publishableKey, fetchImpl }) {
  return async (event) => {
    const userId = authorizedUserId(event);
    const reply = (statusCode, body) => ({ statusCode, headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
    if (!userId) return reply(401, { error: "unauthorized" });
    const authorization = bearerAuthorization(event?.headers);
    if (!authorization) return reply(401, { error: "unauthorized" });
    let query;
    try {
      query = JSON.parse(event?.body ?? "{}").query;
    } catch {
      return reply(400, { error: "invalidRequest" });
    }
    if (typeof query !== "string" || query.length > MAX_QUERY) return reply(400, { error: "invalidRequest" });
    if (!supabaseUrl || !publishableKey || typeof fetchImpl !== "function") {
      return reply(503, { status: "rejected", code: "providerUnavailable" });
    }
    const db = { supabaseUrl, publishableKey, authorization, fetchImpl };
    try {
      const blocked = await callReadOnly({ ...db, name: "mem0_recall_blocked", body: {} });
      if (blocked !== false) {
        if (blocked === true) return reply(200, { context: "", quotes: [] });
        throw new Error("mem0_recall_blocked malformed");
      }
      const found = await mem0.search({ userId, query });
      const lines = String(found?.context ?? "").split("\n");
      const memories = lines.filter((line) => line.startsWith("- "));
      if (memories.length === 0) return reply(200, { context: "", quotes: [] });
      const clean = await redactTexts({ ...db, texts: memories, rpc: "redact_suppressed_text" });
      return reply(200, { context: `## Memory\n${clean.join("\n")}`, quotes: [] });
    } catch {
      return reply(503, { status: "rejected", code: "providerUnavailable" });
    }
  };
}

/**
 * GET /v1/memory/export → { memories: [{ id, memory, metadata }] }: every Mem0 memory of the caller, for
 * "Export my journal" (export_my_data's `mem0` line points here; the app adds these to the file). The user
 * id comes from the authorizer only. Notes are pseudonymized: the app restores names.
 */
export function createMem0ExportHandler({ mem0, authorizedUserId }) {
  return async (event) => {
    const userId = authorizedUserId(event);
    const reply = (statusCode, body) => ({ statusCode, headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
    if (!userId) return reply(401, { error: "unauthorized" });
    try {
      return reply(200, { memories: await mem0.exportUser({ userId }) });
    } catch {
      return reply(503, { status: "rejected", code: "providerUnavailable" });
    }
  };
}

/** The search function serves both read routes (same read-only role). */
export function routeMemoryRead({ search, exportAll }) {
  return (event) => (event?.routeKey === "GET /v1/memory/export" ? exportAll(event) : search(event));
}
