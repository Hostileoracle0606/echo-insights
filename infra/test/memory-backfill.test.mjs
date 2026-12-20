import assert from "node:assert/strict";
import test from "node:test";

import { createMemoryBackfillHandler } from "../lambda/extract-graph/memory-backfill.mjs";

const SEP = "\u0001";
const entry = (n, extra = {}) => ({ text: `text ${n}`, spokenAt: "2026-01-02T10:00:00Z", notebookId: "nb1", entryId: `e${n}`, ...extra });

function setup({ existing = [], redact = (t) => t, redactFails = false, addFails = [], blocked = false, blockedFails = false } = {}) {
  const added = [];
  const redactCalls = [];
  const mem0 = {
    existingEntryIds: async () => new Set(existing),
    addTurn: async (args) => {
      if (addFails.includes(args.entryId)) throw new Error("gemini");
      added.push(args);
    },
  };
  const fetchImpl = async (url, init) => {
    assert.equal(init.headers.authorization, "Bearer user-token");
    if (new URL(url).pathname === "/rest/v1/rpc/mem0_recall_blocked") {
      return blockedFails ? new Response("no", { status: 500 }) : Response.json(blocked);
    }
    // Removed AND forgotten names: a rebuild after a Remove must not add the person back.
    assert.equal(new URL(url).pathname, "/rest/v1/rpc/redact_suppressed_text");
    if (redactFails) return new Response("no", { status: 500 });
    const parts = JSON.parse(init.body).p_text.split(SEP);
    redactCalls.push(parts);
    return Response.json(parts.map(redact).join(SEP));
  };
  const handler = createMemoryBackfillHandler({
    mem0,
    authorizedUserId: (e) => e.requestContext?.authorizer?.lambda?.userId ?? null,
    supabaseUrl: "https://x.supabase.co",
    publishableKey: "pk",
    fetchImpl,
  });
  const call = (entries, { user = "u1", auth = "Bearer user-token", context } = {}) =>
    handler(
      {
        headers: auth ? { authorization: auth } : {},
        requestContext: { authorizer: { lambda: user ? { userId: user } : {} } },
        body: JSON.stringify({ entries }),
      },
      context ?? { getRemainingTimeInMillis: () => 25_000 },
    );
  return { call, added, redactCalls };
}

test("401 without a user or a bearer token", async () => {
  const t = setup();
  assert.equal((await t.call([entry(1)], { user: null })).statusCode, 401);
  assert.equal((await t.call([entry(1)], { auth: null })).statusCode, 401);
  assert.equal(t.added.length, 0);
});

test("400 for a malformed body, an empty list, more than 50 entries or a bad field", async () => {
  const t = setup();
  assert.equal((await t.call([])).statusCode, 400);
  assert.equal((await t.call(Array.from({ length: 51 }, (_, i) => entry(i)))).statusCode, 400);
  assert.equal((await t.call([entry(1, { entryId: "" })])).statusCode, 400);
  assert.equal((await t.call([entry(1, { text: 5 })])).statusCode, 400);
  assert.equal((await t.call([entry(1, { text: "x".repeat(8001) })])).statusCode, 400);
  assert.equal((await t.call("nope")).statusCode, 400);
  assert.equal(t.added.length, 0);
});

test("adds redacted text with dates and ids, in order, through one redaction call", async () => {
  const t = setup({ redact: (s) => s.replace("Ana", "someone") });
  const res = await t.call([entry(1, { text: "Ana ran" }), entry(2)]);
  assert.deepEqual(JSON.parse(res.body), { added: 2, skipped: 0, failed: 0, deferred: 0 });
  assert.equal(t.redactCalls.length, 1);
  const byId = Object.fromEntries(t.added.map((a) => [a.entryId, a]));
  assert.equal(byId.e1.text, "someone ran");
  assert.deepEqual(
    { userId: byId.e2.userId, spokenAt: byId.e2.spokenAt, notebookId: byId.e2.notebookId },
    { userId: "u1", spokenAt: "2026-01-02T10:00:00Z", notebookId: "nb1" },
  );
});

test("skips entries already in Mem0, repeated ids and entries redacted to nothing", async () => {
  const t = setup({ existing: ["e1"], redact: (s) => (s === "text 3" ? "  " : s) });
  const res = await t.call([entry(1), entry(2), entry(2), entry(3)]);
  assert.deepEqual(JSON.parse(res.body), { added: 1, skipped: 3, failed: 0, deferred: 0 });
  assert.deepEqual(t.added.map((a) => a.entryId), ["e2"]);
});

test("fails closed when the redaction is unavailable: nothing is added", async () => {
  const t = setup({ redactFails: true });
  assert.equal((await t.call([entry(1)])).statusCode, 503);
  assert.equal(t.added.length, 0);
});

test("one failed add is counted and does not stop the rest", async () => {
  const t = setup({ addFails: ["e1"] });
  const res = await t.call([entry(1), entry(2)]);
  assert.deepEqual(JSON.parse(res.body), { added: 1, skipped: 0, failed: 1, deferred: 0 });
});

test("stops starting entries when time runs low and reports them as deferred", async () => {
  const t = setup();
  const res = await t.call([entry(1), entry(2), entry(3)], { context: { getRemainingTimeInMillis: () => 3000 } });
  assert.deepEqual(JSON.parse(res.body), { added: 0, skipped: 0, failed: 0, deferred: 3 });
  assert.equal(t.added.length, 0);
});

test("503 when Mem0 is off", async () => {
  const handler = createMemoryBackfillHandler({
    mem0: null,
    authorizedUserId: () => "u1",
    supabaseUrl: "https://x.supabase.co",
    publishableKey: "pk",
    fetchImpl: async () => assert.fail("no calls"),
  });
  const res = await handler({ headers: { authorization: "Bearer t" }, body: JSON.stringify({ entries: [entry(1)] }) });
  assert.equal(res.statusCode, 503);
});

test("while an erasure of the caller's Mem0 store is open, nothing is added: a retryable erasureOpen", async () => {
  const t = setup({ blocked: true });
  const res = await t.call([entry(1), entry(2)]);
  assert.equal(res.statusCode, 409);
  assert.deepEqual(JSON.parse(res.body), { status: "rejected", code: "erasureOpen", retryAfterMs: 30000 });
  assert.equal(t.added.length, 0);
  assert.equal(t.redactCalls.length, 0);
});

test("the erasure check failing adds nothing (503)", async () => {
  const t = setup({ blockedFails: true });
  assert.equal((await t.call([entry(1)])).statusCode, 503);
  assert.equal(t.added.length, 0);
});
