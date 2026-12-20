import assert from "node:assert/strict";
import test from "node:test";

import { authorizedUserId, createExtractGraphHandler } from "../lambda/extract-graph/core.mjs";
import { createMem0ExportHandler, createMem0Memory, createMem0SearchHandler, memoryDate } from "../lambda/extract-graph/mem0.mjs";

const notebookId = "00000000-0000-4000-8000-000000000001";

function fakeMemory() {
  const added = [];
  return {
    added,
    add: async (messages, options) => added.push({ messages, options }),
    search: async (query, options) => ({
      results: [
        { memory: "User has added 25 new postcards", metadata: { date: "2023-11-30" } },
        { memory: "User has added 17 new postcards", metadata: { date: "2023-08-11" } },
      ].map((r) => ({ ...r, query, options })),
    }),
    deleteAll: async () => {},
  };
}

function event(body, userId = "user-123") {
  return {
    headers: { authorization: "Bearer signed-user-token" },
    pathParameters: { notebookId },
    requestContext: { authorizer: { lambda: userId ? { userId } : {} } },
    body: JSON.stringify(body),
  };
}

const turn = (overrides = {}) => ({
  version: 3,
  turnId: "turn-1",
  extractorVersion: "gemini/extract_graph/v2",
  text: "Priya and I added 8 more postcards.",
  mode: "granular",
  spokenAt: "2023-11-30T09:00:00-05:00",
  context: { entities: [], relations: [], recentConversation: [], answeringFollowUp: null },
  ...overrides,
});

const geminiOk = {
  ok: true,
  status: 200,
  json: async () => ({
    candidates: [{ content: { parts: [{ functionCall: { name: "extract_graph",
      args: { entities: [{ name: "postcards", type: "concept" }], relations: [], supersedes: [] } } }] } }],
  }),
};

function handler({ mem0, acquire = { status: "acquired" }, calls = [], mem0WaitMs, provider = geminiOk, order = [] } = {}) {
  return createExtractGraphHandler({
    supabaseUrl: "https://example.supabase.co",
    publishableKey: "public-test-key",
    getPermanentCredential: async () => "permanent-test-key",
    acquireExtraction: async () => acquire,
    completeExtraction: async ({ patch }) => {
      order.push("completeExtraction");
      return { status: "completed", patch };
    },
    newOwnerToken: () => "owner-test",
    ...(mem0WaitMs === undefined ? {} : { mem0WaitMs }),
    now: () => 1_800_000_000_000,
    sleep: async () => {},
    mem0,
    fetchImpl: async (url) => {
      const u = String(url);
      calls.push(new URL(u).pathname);
      if (u.includes("/rest/v1/notebooks")) return { ok: true, json: async () => [{ id: notebookId }] };
      if (u.includes("/rest/v1/")) throw new Error(`unexpected database call ${u}`);
      return provider;
    },
  });
}

test("memoryDate keeps the day the turn was said", () => {
  assert.equal(memoryDate("2023-11-30T09:00:00-05:00"), "2023-11-30");
  assert.equal(memoryDate(undefined, Date.UTC(2026, 0, 2)), "2026-01-02");
});

test("a newly extracted turn is added to Mem0 as the phone sent it (redacted there, LM-94), dated", async () => {
  const memory = fakeMemory();
  const calls = [];
  const res = await handler({ mem0: createMem0Memory({ memory }), calls })(
    event(turn({ text: "someone and I added 8 more postcards." })),
  );

  assert.equal(res.statusCode, 200);
  // Mem0 does not widen the handler's database access: still the one notebook read.
  assert.deepEqual(calls.filter((p) => p.startsWith("/rest/v1/")), ["/rest/v1/notebooks"]);
  assert.equal(memory.added.length, 1);
  assert.deepEqual(memory.added[0].messages, [{ role: "user", content: "someone and I added 8 more postcards." }]);
  assert.deepEqual(memory.added[0].options, { userId: "user-123", metadata: { date: "2023-11-30", notebookId, entryId: "turn-1" } });
});

test("a cached extraction (a retry) adds nothing to Mem0", async () => {
  const memory = fakeMemory();
  const patch = { entities: [], relations: [], supersedes: [] };
  const res = await handler({ mem0: createMem0Memory({ memory }), acquire: { status: "completed", patch } })(event(turn()));

  assert.equal(res.statusCode, 200);
  assert.equal(memory.added.length, 0);
});

test("a Mem0 failure never changes the extraction reply", async () => {
  const memory = { ...fakeMemory(), add: async () => { throw new Error("mem0 down"); } };
  const res = await handler({ mem0: createMem0Memory({ memory }) })(event(turn()));

  assert.equal(res.statusCode, 200);
  assert.ok(JSON.parse(res.body).patch);
});

// The search route's database: the read-only functions only, as the user.
function searchDb({ blocked = false, suppressed = [], fail = null } = {}) {
  const calls = [];
  const fetchImpl = async (url, init = {}) => {
    const path = new URL(String(url)).pathname;
    calls.push({ path, authorization: init.headers?.authorization });
    if (fail === path) return { ok: false, status: 500, json: async () => ({}) };
    if (path === "/rest/v1/rpc/mem0_recall_blocked") return { ok: true, json: async () => blocked };
    if (path === "/rest/v1/rpc/redact_suppressed_text") {
      const text = suppressed.reduce((out, n) => out.replaceAll(n, "someone"), JSON.parse(init.body).p_text);
      return { ok: true, json: async () => text };
    }
    throw new Error(`unexpected call ${path}`);
  };
  return { calls, fetchImpl };
}

const searchHandler = (memory, db) =>
  createMem0SearchHandler({
    mem0: createMem0Memory({ memory }),
    authorizedUserId,
    supabaseUrl: "https://example.supabase.co",
    publishableKey: "public-test-key",
    fetchImpl: db.fetchImpl,
  });

test("search returns the user's memories as dated lines, scoped to that user", async () => {
  const memory = fakeMemory();
  const db = searchDb();
  const res = await searchHandler(memory, db)(event({ query: "how many postcards" }));
  const body = JSON.parse(res.body);

  assert.equal(res.statusCode, 200);
  assert.equal(body.context,
    "## Memory\n- User has added 25 new postcards (said 2023-11-30)\n- User has added 17 new postcards (said 2023-08-11)");
  assert.deepEqual(body.quotes, []);
  // As the user, through the read-only functions only.
  assert.deepEqual(db.calls.map((c) => c.path), ["/rest/v1/rpc/mem0_recall_blocked", "/rest/v1/rpc/redact_suppressed_text"]);
  assert.ok(db.calls.every((c) => c.authorization === "Bearer signed-user-token"));
});

test("search runs removed and forgotten names out of Mem0's lines (redact_suppressed_text)", async () => {
  const memory = {
    ...fakeMemory(),
    search: async () => ({ results: [{ memory: "User went hiking with Dana Whitfield", metadata: { date: "2023-11-30" } }] }),
  };
  const res = await searchHandler(memory, searchDb({ suppressed: ["Dana Whitfield"] }))(event({ query: "hiking" }));
  assert.equal(res.statusCode, 200);
  assert.equal(JSON.parse(res.body).context, "## Memory\n- User went hiking with someone (said 2023-11-30)");
});

test("search answers nothing from Mem0 while a forget's erasure of the store is pending", async () => {
  let searched = false;
  const memory = { ...fakeMemory(), search: async () => { searched = true; return { results: [] }; } };
  const res = await searchHandler(memory, searchDb({ blocked: true }))(event({ query: "postcards" }));
  assert.equal(res.statusCode, 200);
  assert.deepEqual(JSON.parse(res.body), { context: "", quotes: [] });
  assert.equal(searched, false);
});

test("search fails closed when either check is unavailable", async () => {
  for (const fail of ["/rest/v1/rpc/mem0_recall_blocked", "/rest/v1/rpc/redact_suppressed_text"]) {
    const res = await searchHandler(fakeMemory(), searchDb({ fail }))(event({ query: "postcards" }));
    assert.equal(res.statusCode, 503, fail);
  }
  const unconfigured = createMem0SearchHandler({ mem0: createMem0Memory({ memory: fakeMemory() }), authorizedUserId });
  assert.equal((await unconfigured(event({ query: "postcards" }))).statusCode, 503);
});

test("search refuses a request without an authorized user", async () => {
  const search = searchHandler(fakeMemory(), searchDb());
  assert.equal((await search(event({ query: "postcards" }, null))).statusCode, 401);
});

test("the Mem0 routes' database client allows only the read-only functions", async () => {
  const { callReadOnly, mem0ReadOnlyFunctions } = await import("../lambda/extract-graph/mem0-redact.mjs");
  assert.deepEqual([...mem0ReadOnlyFunctions].sort(), ["mem0_recall_blocked", "redact_forgotten_text", "redact_suppressed_text"]);
  for (const name of ["commit_notebook", "forget_entity", "claim_mem0_erasures", "record_memory_facts"]) {
    await assert.rejects(
      callReadOnly({ supabaseUrl: "https://example.supabase.co", publishableKey: "k", authorization: "Bearer t",
        fetchImpl: async () => { throw new Error("must not be called"); }, name }),
      /not allowed/,
    );
  }
});

test("the extractor's increment is kept as a change, never with a previous value", async () => {
  const memory = fakeMemory();
  const handle = createExtractGraphHandler({
    supabaseUrl: "https://example.supabase.co", publishableKey: "k", getPermanentCredential: async () => "p",
    acquireExtraction: async () => ({ status: "acquired" }), completeExtraction: async ({ patch }) => ({ status: "completed", patch }),
    newOwnerToken: () => "o", now: () => 1_800_000_000_000, sleep: async () => {}, mem0: createMem0Memory({ memory }),
    fetchImpl: async (url, init = {}) => {
      const u = String(url);
      if (u.includes("/rest/v1/notebooks")) return { ok: true, json: async () => [{ id: notebookId }] };
      if (u.includes("/rest/v1/")) throw new Error(`unexpected database call ${u}`);
      return { ok: true, status: 200, json: async () => ({ candidates: [{ content: { parts: [{ functionCall: { name: "extract_graph", args: {
        entities: [{ name: "coins", type: "concept" }], relations: [], supersedes: [],
        facts: [
          { entity: "coins", attribute: "count", valueNum: 1, status: "confirmed", change: "increment", previousValueNum: 37 },
          { entity: "coins", attribute: "goal", valueNum: 50, status: "proposed", change: "increment" },
        ] } } }] } }] }) };
    },
  });
  const body = JSON.parse((await handle(event(turn({ text: "I picked up another coin." })))).body);
  assert.deepEqual(body.patch.facts, [
    { entity: "coins", attribute: "count", valueNum: 1, status: "confirmed", change: "increment" },
    { entity: "coins", attribute: "goal", valueNum: 50, status: "proposed" },
  ]);
});

test("export returns the caller's own Mem0 memories, user id from the authorizer only", async () => {
  const asked = [];
  const mem0 = { exportUser: async ({ userId }) => { asked.push(userId); return [{ id: "m1", memory: "User likes tea", metadata: { date: "2023-11-30" } }]; } };
  const handle = createMem0ExportHandler({ mem0, authorizedUserId });
  const res = await handle({ ...event({}), queryStringParameters: { userId: "someone-else" } });
  assert.equal(res.statusCode, 200);
  assert.deepEqual(JSON.parse(res.body), { memories: [{ id: "m1", memory: "User likes tea", metadata: { date: "2023-11-30" } }] });
  assert.deepEqual(asked, ["user-123"]);
  assert.equal((await handle(event({}, null))).statusCode, 401);
  const failing = createMem0ExportHandler({ mem0: { exportUser: async () => { throw new Error("db"); } }, authorizedUserId });
  assert.equal((await failing(event({}))).statusCode, 503);
});

test("the search function routes GET /v1/memory/export to the export handler", async () => {
  const { routeMemoryRead } = await import("../lambda/extract-graph/mem0.mjs");
  const route = routeMemoryRead({ search: async () => "search", exportAll: async () => "export" });
  assert.equal(await route({ routeKey: "GET /v1/memory/export" }), "export");
  assert.equal(await route({ routeKey: "POST /v1/memory/search" }), "search");
});

test("the extraction reply waits on a slow Mem0 add for a bounded time only", async () => {
  const mem0 = { addTurn: () => new Promise(() => {}) }; // never settles
  const started = Date.now();
  const res = await handler({ mem0, mem0WaitMs: 50 })(event(turn()));
  assert.equal(res.statusCode, 200);
  assert.ok(Date.now() - started < 2000);
});

test("the Mem0 add starts only after the extraction has completed, and not when it failed", async () => {
  const order = [];
  const mem0 = { addTurn: async () => order.push("addTurn") };
  await handler({ mem0, order })(event(turn()));
  assert.deepEqual(order, ["completeExtraction", "addTurn"]);

  const failed = [];
  const down = { ok: false, status: 500, json: async () => ({}) };
  const res = await handler({ mem0: { addTurn: async () => failed.push("addTurn") }, provider: down })(event(turn()));
  assert.equal(res.statusCode, 503);
  assert.deepEqual(failed, []);
});

test("addTurn is idempotent per turn id: a turn already in Mem0 is not added again", async () => {
  const stored = [];
  const memory = {
    add: async (messages, options) => stored.push({ ...options.metadata, user_id: options.userId }),
    getAll: async ({ filters, topK }) => ({
      results: stored
        .filter((m) => Object.entries(filters).every(([k, v]) => m[k] === v))
        .slice(0, topK)
        .map((m, i) => ({ id: `m${i}`, metadata: m })),
    }),
  };
  const mem0 = createMem0Memory({ memory });
  await mem0.addTurn({ userId: "u1", text: "I bought a coin", notebookId, turnId: "turn-1" });
  await mem0.addTurn({ userId: "u1", text: "I bought a coin", notebookId, turnId: "turn-1" });
  await mem0.addTurn({ userId: "u2", text: "I bought a coin", notebookId, turnId: "turn-1" });
  assert.equal(stored.length, 2);
});

test("search refuses a query over 2000 characters", async () => {
  let searched = false;
  const memory = { ...fakeMemory(), search: async () => { searched = true; return { results: [] }; } };
  const res = await searchHandler(memory, searchDb())(event({ query: "x".repeat(2001) }));
  assert.equal(res.statusCode, 400);
  assert.equal(searched, false);
});
