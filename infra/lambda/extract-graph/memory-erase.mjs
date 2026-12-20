// Drains the Mem0 erasure queue (public.mem0_erasures). Rows are queued in Postgres in the same transaction
// as the change that caused them (account deletion, notebook/entry delete, forget a person). pg_net calls
// POST /v1/memory/erase with the internal secret, and a pg_cron sweep calls it again as a backup.
//
// Every helper is idempotent, so a row claimed twice or retried after a failure is safe. A row is finished
// only after its helper has run; with Mem0 off the route answers 503 and claims nothing, so rows stay open.
// A row that failed 10 times is not dropped: the database re-arms it every 6 hours (retry_after), and every
// drain reports mem0_erasure_health as metrics, which alarm on a stuck or overdue (> 15 min) row.
//
// kind → action: user → forgetUser; notebook → deleteNotebook(target); entry → deleteEntry(target);
// person → forgetUser (the whole store is erased and the device re-sends its pseudonymized journal; the
// server never re-adds journal text itself).

import { createHash, timingSafeEqual } from "node:crypto";

import { emitMetrics as emitMem0Metrics } from "./mem0-guard.mjs";

const reply = (statusCode, body) => ({ statusCode, headers: { "content-type": "application/json" }, body: JSON.stringify(body) });

/** Constant-time string comparison (digests first, so lengths never leak). */
export function safeEqual(a, b) {
  const da = createHash("sha256").update(String(a)).digest();
  const db = createHash("sha256").update(String(b)).digest();
  return timingSafeEqual(da, db);
}

function headerValue(headers, name) {
  if (!headers) return undefined;
  for (const [key, value] of Object.entries(headers)) if (key.toLowerCase() === name) return value;
  return undefined;
}

export async function eraseOne(mem0, { userId, kind, target }) {
  if (typeof userId !== "string" || !userId) throw new Error("missing userId");
  switch (kind) {
    case "user":
    case "person":
      return mem0.forgetUser({ userId });
    case "notebook":
      if (!target) throw new Error("missing target");
      return mem0.deleteNotebook({ userId, notebookId: String(target) });
    case "entry":
      if (!target) throw new Error("missing target");
      return mem0.deleteEntry({ userId, entryId: String(target) });
    default:
      throw new Error("unknown kind");
  }
}

export function createMemoryEraseHandler({
  mem0,
  readInternalSecret,
  readServiceKey,
  supabaseUrl,
  fetchImpl,
  now = () => Date.now(),
  batchSize = 20,
  maxBatches = 25,
  budgetMs = 20_000,
  reserveMs = 4_000,
  // CloudWatch metrics for the erasure alarms: rows stuck at the attempt cap and rows open > 15 minutes.
  emitMetrics = emitMem0Metrics,
}) {
  async function rpc(name, body, serviceKey) {
    const response = await fetchImpl(new URL(`/rest/v1/rpc/${name}`, supabaseUrl), {
      method: "POST",
      headers: {
        accept: "application/json",
        "content-type": "application/json",
        apikey: serviceKey,
        authorization: `Bearer ${serviceKey}`,
      },
      body: JSON.stringify(body),
      signal: AbortSignal.timeout(5000),
    });
    if (!response.ok) throw new Error(`${name} failed`);
    const text = await response.text();
    return text ? JSON.parse(text) : null;
  }

  return async (event, context) => {
    let expected;
    try {
      expected = (await readInternalSecret())?.trim();
    } catch {
      return reply(503, { error: "unavailable" });
    }
    const supplied = headerValue(event?.headers, "x-internal-secret");
    if (!expected || typeof supplied !== "string" || !safeEqual(supplied, expected)) {
      return reply(401, { error: "unauthorized" });
    }
    // Every authenticated run reports, whatever it answers (the heartbeat alarm watches DrainHeartbeat;
    // the stuck/overdue alarms watch the counts, zeros included). Without the service key the counts
    // can't be read, so only the heartbeat goes out: a missing count is never reported as zero.
    let serviceKey = null;
    const answer = async (statusCode, body) => {
      const values = { DrainHeartbeat: 1 };
      if (serviceKey) {
        try {
          const health = await rpc("mem0_erasure_health", {}, serviceKey);
          if (health && Number.isFinite(health.stuck) && Number.isFinite(health.overdue)) {
            values.ErasuresStuck = health.stuck;
            values.ErasuresOverdue = health.overdue;
          }
        } catch {
          // heartbeat only
        }
      }
      emitMetrics(values);
      return reply(statusCode, body);
    };

    try {
      serviceKey = (await readServiceKey())?.trim() || null;
    } catch {
      serviceKey = null;
    }
    // Mem0 off or unconfigured: claim nothing, so no row is finished without a helper run.
    if (!mem0) return answer(503, { error: "mem0Disabled" });
    if (!serviceKey) return answer(503, { error: "unavailable" });

    const startedAt = now();
    const timeLeft = () =>
      typeof context?.getRemainingTimeInMillis === "function"
        ? context.getRemainingTimeInMillis()
        : budgetMs - (now() - startedAt);
    let done = 0;
    let failed = 0;
    let more = false;

    for (let batch = 0; batch < maxBatches; batch += 1) {
      if (timeLeft() < reserveMs) {
        more = true;
        break;
      }
      let rows;
      try {
        rows = await rpc("claim_mem0_erasures", { p_limit: batchSize }, serviceKey);
      } catch {
        return answer(503, { error: "queueUnavailable", done, failed });
      }
      if (!Array.isArray(rows) || rows.length === 0) break;
      let batchFailed = 0;
      for (const row of rows) {
        let error = null;
        try {
          await eraseOne(mem0, row ?? {});
        } catch (e) {
          error = String(e?.message ?? "erase failed").slice(0, 200) || "erase failed";
        }
        try {
          await rpc("finish_mem0_erasure", { p_id: row.id, p_error: error }, serviceKey);
        } catch {
          // Left claimed; the database's sweep reclaims it and the helper is idempotent.
          error ??= "finish failed";
        }
        if (error) {
          failed += 1;
          batchFailed += 1;
        } else {
          done += 1;
        }
      }
      // A failing row is retried by the next sweep, not in a tight loop here.
      if (batchFailed > 0) break;
      if (rows.length < batchSize) break;
      if (batch === maxBatches - 1) more = true;
    }
    return answer(200, { done, failed, more });
  };
}
