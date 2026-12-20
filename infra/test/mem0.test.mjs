import assert from "node:assert/strict";
import test from "node:test";

import { authorizedUserId, createExtractGraphHandler } from "../lambda/extract-graph/core.mjs";
import { createMem0Memory, createMem0SearchHandler, memoryDate } from "../lambda/extract-graph/mem0.mjs";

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

function handler({ mem0, acquire = { status: "acquired" }, forgotten = [] } = {}) {
  return createExtractGraphHandler({
    supabaseUrl: "https://example.supabase.co",
    publishableKey: "public-test-key",
    getPermanentCredential: async () => "permanent-test-key",
    acquireExtraction: async () => acquire,
    completeExtraction: async ({ patch }) => ({ status: "completed", patch }),
    newOwnerToken: () => "owner-test",
    now: () => 1_800_000_000_000,
    sleep: async () => {},
    mem0,
    fetchImpl: async (url, init = {}) => {
      const u = String(url);
      if (u.includes("/rest/v1/notebooks")) return { ok: true, json: async () => [{ id: notebookId }] };
      if (u.includes("redact_forgotten_text")) {
        const text = forgotten.reduce((out, n) => out.replaceAll(n, "someone"), JSON.parse(init.body).p_text);
        return { ok: true, json: async () => text };
      }
      if (u.includes("list_memory_fact_keys")) return { ok: true, json: async () => [] };
      return geminiOk;
    },
  });
}

test("memoryDate keeps the day the turn was said", () => {
  assert.equal(memoryDate("2023-11-30T09:00:00-05:00"), "2023-11-30");
  assert.equal(memoryDate(undefined, Date.UTC(2026, 0, 2)), "2026-01-02");
});

test("a newly extracted turn is added to Mem0, forget-redacted and dated", async () => {
  const memory = fakeMemory();
  const res = await handler({ mem0: createMem0Memory({ memory }), forgotten: ["Priya"] })(event(turn()));

  assert.equal(res.statusCode, 200);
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

test("search returns the user's memories as dated lines, scoped to that user", async () => {
  const memory = fakeMemory();
  const search = createMem0SearchHandler({ mem0: createMem0Memory({ memory }), authorizedUserId });
  const res = await search(event({ query: "how many postcards" }));
  const body = JSON.parse(res.body);

  assert.equal(res.statusCode, 200);
  assert.equal(body.context,
    "## Memory\n- User has added 25 new postcards (said 2023-11-30)\n- User has added 17 new postcards (said 2023-08-11)");
  assert.deepEqual(body.quotes, []);
});

test("search refuses a request without an authorized user", async () => {
  const search = createMem0SearchHandler({ mem0: createMem0Memory({ memory: fakeMemory() }), authorizedUserId });
  assert.equal((await search(event({ query: "postcards" }, null))).statusCode, 401);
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
      if (u.includes("redact_forgotten_text")) return { ok: true, json: async () => JSON.parse(init.body).p_text };
      if (u.includes("list_memory_fact_keys")) return { ok: true, json: async () => [] };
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
