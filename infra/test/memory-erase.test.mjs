import assert from "node:assert/strict";
import test from "node:test";

import { createMemoryEraseHandler, safeEqual } from "../lambda/extract-graph/memory-erase.mjs";

const SECRET = "s3cret-value";

function setup({ queue = [], failWith = {}, claimFails = false, finishFails = false, mem0 = undefined,
  health = { stuck: 0, overdue: 0 }, healthFails = false, serviceKeyFails = false } = {}) {
  const calls = [];
  const finished = [];
  const metrics = [];
  const pending = [...queue];
  const fake = mem0 === undefined
    ? Object.fromEntries(
        ["forgetUser", "deleteNotebook", "deleteEntry"].map((name) => [
          name,
          async (args) => {
            calls.push([name, args]);
            if (failWith[name]) throw new Error(failWith[name]);
          },
        ]),
      )
    : mem0;
  const fetchImpl = async (url, init) => {
    const name = new URL(url).pathname.split("/").pop();
    const body = JSON.parse(init.body);
    assert.equal(init.headers.authorization, "Bearer service-key");
    assert.equal(init.headers.apikey, "service-key");
    if (name === "mem0_erasure_health") {
      if (healthFails) return new Response("no", { status: 500 });
      return Response.json(health);
    }
    if (name === "claim_mem0_erasures") {
      if (claimFails) return new Response("no", { status: 500 });
      return Response.json(pending.splice(0, body.p_limit));
    }
    if (finishFails) return new Response("no", { status: 500 });
    finished.push(body);
    return new Response(null, { status: 204 });
  };
  const handler = createMemoryEraseHandler({
    mem0: fake,
    readInternalSecret: async () => SECRET,
    readServiceKey: async () => {
      if (serviceKeyFails) throw new Error("secrets down");
      return "service-key";
    },
    supabaseUrl: "https://x.supabase.co",
    fetchImpl,
    batchSize: 2,
    emitMetrics: (m) => metrics.push(m),
  });
  const call = (headers = { "x-internal-secret": SECRET }) => handler({ headers, body: "{}" }, { getRemainingTimeInMillis: () => 25_000 });
  return { call, calls, finished, pending, metrics };
}

const row = (id, kind, target = null) => ({ id, userId: `u${id}`, kind, target });

test("safeEqual compares in constant form and rejects different strings", () => {
  assert.equal(safeEqual("a", "a"), true);
  assert.equal(safeEqual("a", "b"), false);
  assert.equal(safeEqual("short", "a-much-longer-string"), false);
});

test("a missing or wrong secret is 401 and claims nothing", async () => {
  const t = setup({ queue: [row(1, "user")] });
  assert.equal((await t.call({})).statusCode, 401);
  assert.equal((await t.call({ "x-internal-secret": "nope" })).statusCode, 401);
  assert.equal(t.pending.length, 1);
  assert.equal(t.calls.length, 0);
});

test("the header name is matched case-insensitively", async () => {
  const t = setup();
  assert.equal((await t.call({ "X-Internal-Secret": SECRET })).statusCode, 200);
});

test("each kind runs its helper and the row is finished without an error", async () => {
  const t = setup({ queue: [row(1, "user"), row(2, "notebook", "nb1"), row(3, "entry", "e1"), row(4, "person")] });
  const res = await t.call();
  assert.equal(res.statusCode, 200);
  assert.deepEqual(JSON.parse(res.body), { done: 4, failed: 0, more: false });
  assert.deepEqual(t.calls, [
    ["forgetUser", { userId: "u1" }],
    ["deleteNotebook", { userId: "u2", notebookId: "nb1" }],
    ["deleteEntry", { userId: "u3", entryId: "e1" }],
    ["forgetUser", { userId: "u4" }],
  ]);
  assert.deepEqual(t.finished, [1, 2, 3, 4].map((p_id) => ({ p_id, p_error: null })));
});

test("a failing helper records the error and the loop stops for the next sweep", async () => {
  const t = setup({ queue: [row(1, "notebook", "nb1"), row(2, "user"), row(3, "user")], failWith: { deleteNotebook: "db down" } });
  const res = await t.call();
  assert.deepEqual(JSON.parse(res.body), { done: 1, failed: 1, more: false });
  assert.deepEqual(t.finished, [{ p_id: 1, p_error: "db down" }, { p_id: 2, p_error: null }]);
  assert.equal(t.pending.length, 1, "later batches are left for the next sweep");
});

test("a notebook or entry row without a target, or an unknown kind, is finished with an error", async () => {
  const t = setup({ queue: [row(1, "notebook"), row(2, "weird")] });
  await t.call();
  assert.deepEqual(t.finished.map((f) => f.p_error), ["missing target", "unknown kind"]);
  assert.equal(t.calls.length, 0);
});

test("it keeps claiming until the queue is empty", async () => {
  const t = setup({ queue: Array.from({ length: 5 }, (_, i) => row(i + 1, "user")) });
  const res = await t.call();
  assert.deepEqual(JSON.parse(res.body), { done: 5, failed: 0, more: false });
});

test("it stops when the time budget is near and says there is more", async () => {
  const t = setup({ queue: [row(1, "user")] });
  const handler = createMemoryEraseHandler({
    mem0: { forgetUser: async () => {} },
    readInternalSecret: async () => SECRET,
    readServiceKey: async () => "service-key",
    emitMetrics: () => {},
    supabaseUrl: "https://x.supabase.co",
    fetchImpl: async () => assert.fail("must not claim"),
  });
  const res = await handler({ headers: { "x-internal-secret": SECRET } }, { getRemainingTimeInMillis: () => 1000 });
  assert.deepEqual(JSON.parse(res.body), { done: 0, failed: 0, more: true });
  assert.equal(t.pending.length, 1);
});

test("Mem0 off answers 503 and claims nothing", async () => {
  const t = setup({ queue: [row(1, "user")], mem0: null });
  assert.equal((await t.call()).statusCode, 503);
  assert.equal(t.pending.length, 1);
});

test("a claim failure is 503; a finish failure counts as failed", async () => {
  assert.equal((await setup({ claimFails: true }).call()).statusCode, 503);
  const t = setup({ queue: [row(1, "user")], finishFails: true });
  assert.deepEqual(JSON.parse((await t.call()).body), { done: 0, failed: 1, more: false });
});

test("running the same row again is harmless (idempotent helpers, repeated claim)", async () => {
  const t = setup({ queue: [row(1, "user"), row(1, "user")] });
  const res = await t.call();
  assert.equal(JSON.parse(res.body).done, 2);
});

test("each drain reports stuck and overdue erasures as metrics (the alarm's source)", async () => {
  const t = setup({ queue: [row(1, "entry", "t1")], health: { stuck: 2, overdue: 3 } });
  const res = await t.call();
  assert.equal(res.statusCode, 200);
  assert.deepEqual(t.metrics, [{ DrainHeartbeat: 1, ErasuresStuck: 2, ErasuresOverdue: 3 }]);
});

test("a failed health read changes nothing else; the heartbeat is still sent", async () => {
  const t = setup({ queue: [row(1, "entry", "t1")], healthFails: true });
  const res = await t.call();
  assert.equal(res.statusCode, 200);
  assert.equal(JSON.parse(res.body).done, 1);
  assert.deepEqual(t.metrics, [{ DrainHeartbeat: 1 }]);
});

test("an empty queue still reports the heartbeat and zero counts", async () => {
  const t = setup({ queue: [] });
  assert.equal((await t.call()).statusCode, 200);
  assert.deepEqual(t.metrics, [{ DrainHeartbeat: 1, ErasuresStuck: 0, ErasuresOverdue: 0 }]);
});

test("the 503 paths report too: Mem0 off, queue unavailable, service key unavailable", async () => {
  const off = setup({ queue: [row(1, "user")], mem0: null, health: { stuck: 1, overdue: 1 } });
  assert.equal((await off.call()).statusCode, 503);
  assert.deepEqual(off.metrics, [{ DrainHeartbeat: 1, ErasuresStuck: 1, ErasuresOverdue: 1 }]);
  assert.equal(off.pending.length, 1, "nothing claimed with Mem0 off");

  const claim = setup({ queue: [row(1, "user")], claimFails: true });
  assert.equal((await claim.call()).statusCode, 503);
  assert.deepEqual(claim.metrics, [{ DrainHeartbeat: 1, ErasuresStuck: 0, ErasuresOverdue: 0 }]);

  const key = setup({ queue: [row(1, "user")], serviceKeyFails: true });
  assert.equal((await key.call()).statusCode, 503);
  assert.deepEqual(key.metrics, [{ DrainHeartbeat: 1 }]);
});

test("an unauthenticated call is no heartbeat", async () => {
  const t = setup();
  assert.equal((await t.call({ "x-internal-secret": "nope" })).statusCode, 401);
  assert.deepEqual(t.metrics, []);
});

test("the metric line is numbers only, in CloudWatch's embedded metric format", async () => {
  const { metricLine } = await import("../lambda/extract-graph/mem0-guard.mjs");
  const line = JSON.parse(metricLine({ DrainHeartbeat: 1, ErasuresStuck: 1, ErasuresOverdue: 0, bogus: "Dana" }, 1_800_000_000_000));
  assert.deepEqual(line, {
    _aws: { Timestamp: 1_800_000_000_000, CloudWatchMetrics: [{ Namespace: "EchoInsights/Mem0", Dimensions: [[]],
      Metrics: [{ Name: "DrainHeartbeat", Unit: "Count" }, { Name: "ErasuresStuck", Unit: "Count" }, { Name: "ErasuresOverdue", Unit: "Count" }] }] },
    DrainHeartbeat: 1,
    ErasuresStuck: 1,
    ErasuresOverdue: 0,
  });
});

test("the metric line reaches stdout unwrapped under Lambda's JSON log format", async () => {
  // Lambda replaces console before our code loads, and with JSON logs wraps each line in {"message": "..."}:
  // CloudWatch then finds no metric in it. Seen live on 2026-12-21: the drain ran, its heartbeat never recorded.
  const { execFileSync } = await import("node:child_process");
  const guard = new URL("../lambda/extract-graph/mem0-guard.mjs", import.meta.url).href;
  const out = execFileSync(process.execPath, ["--input-type=module", "-e", `
    for (const level of ["error", "warn", "log", "info", "debug"])
      console[level] = (message) => process.stdout.write(JSON.stringify({ level, message }) + "\\n");
    const { emitMetrics } = await import(${JSON.stringify(guard)});
    emitMetrics({ DrainHeartbeat: 1 });
    console.log("Dana's note");
  `], { encoding: "utf8" });
  const [metric, guarded, ...rest] = out.trimEnd().split("\n").map((line) => JSON.parse(line));
  assert.equal(metric.DrainHeartbeat, 1);
  assert.equal(metric._aws.CloudWatchMetrics[0].Namespace, "EchoInsights/Mem0");
  assert.ok(guarded.message && !out.includes("Dana"), "other console output is still guarded");
  assert.deepEqual(rest, []);
});
