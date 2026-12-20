// POST /v1/memory/backfill { entries: [{ text, spokenAt, notebookId, entryId }] } (user authorizer).
//
// Existing journals have no Mem0 memories. The device sends its stored entries, oldest first, already
// pseudonymized on the device; this route applies the database's redact_suppressed_text (removed and
// forgotten names, as the user: a rebuild after a Remove or a Forget must not add the person back), then
// adds each entry with mem0.addTurn. While an erasure of the user's store is open it adds nothing and
// answers 409 erasureOpen (retryable).
//
// Idempotent per entryId: entries whose id is already in the user's Mem0 metadata are skipped (one scan of
// the user's memories per call), as are repeated ids within a call. Not atomic across concurrent calls: two
// simultaneous calls with the same entry could add it twice, so the device sends one call at a time.
// API Gateway cuts a request at 30 s and each add makes several Gemini calls, so the route works through the
// batch with limited concurrency and stops starting entries when time runs low; those come back as
// `deferred` and are simply sent again (a resend of an added entry is skipped).

import { bearerAuthorization } from "./core.mjs";
import { callReadOnly, redactTexts } from "./mem0-redact.mjs";

// While an erasure of the caller's Mem0 store is queued or running, an add would be wiped by it (or, for a
// forget, re-add text the erasure is meant to remove before the rebuild): the phone waits and retries.
const ERASURE_RETRY_MS = 30_000;

const MAX_ENTRIES = 50;
const MAX_TEXT = 8000;
const MAX_ID = 128;

const reply = (statusCode, body) => ({ statusCode, headers: { "content-type": "application/json" }, body: JSON.stringify(body) });

function parseEntries(event) {
  let body;
  try {
    const raw = typeof event?.body === "string" ? event.body : "";
    body = JSON.parse(event?.isBase64Encoded ? Buffer.from(raw, "base64").toString("utf8") : raw);
  } catch {
    return null;
  }
  const entries = body?.entries;
  if (!Array.isArray(entries) || entries.length === 0 || entries.length > MAX_ENTRIES) return null;
  const id = (v) => typeof v === "string" && v.length > 0 && v.length <= MAX_ID;
  for (const e of entries) {
    if (!e || typeof e !== "object") return null;
    if (typeof e.text !== "string" || e.text.length > MAX_TEXT) return null;
    if (typeof e.spokenAt !== "string" || e.spokenAt.length > 64) return null;
    if (!id(e.notebookId) || !id(e.entryId)) return null;
  }
  return entries.map(({ text, spokenAt, notebookId, entryId }) => ({ text, spokenAt, notebookId, entryId }));
}

export function createMemoryBackfillHandler({
  mem0,
  authorizedUserId,
  supabaseUrl,
  publishableKey,
  fetchImpl,
  now = () => Date.now(),
  concurrency = 4,
  budgetMs = 22_000,
  reserveMs = 8_000,
}) {
  return async (event, context) => {
    const userId = authorizedUserId(event);
    if (!userId) return reply(401, { error: "unauthorized" });
    const authorization = bearerAuthorization(event?.headers);
    if (!authorization) return reply(401, { error: "unauthorized" });
    if (!mem0) return reply(503, { status: "rejected", code: "providerUnavailable" });
    const entries = parseEntries(event);
    if (!entries) return reply(400, { error: "invalidRequest" });

    const startedAt = now();
    const timeLeft = () =>
      typeof context?.getRemainingTimeInMillis === "function"
        ? context.getRemainingTimeInMillis()
        : budgetMs - (now() - startedAt);

    const db = { supabaseUrl, publishableKey, authorization, fetchImpl };
    try {
      const blocked = await callReadOnly({ ...db, name: "mem0_recall_blocked", body: {} });
      if (blocked !== false) {
        if (blocked !== true) throw new Error("mem0_recall_blocked malformed");
        return reply(409, { status: "rejected", code: "erasureOpen", retryAfterMs: ERASURE_RETRY_MS });
      }
    } catch {
      return reply(503, { status: "rejected", code: "providerUnavailable" });
    }

    let texts;
    let existing;
    try {
      [texts, existing] = await Promise.all([
        redactTexts({ ...db, texts: entries.map((e) => e.text), rpc: "redact_suppressed_text" }),
        mem0.existingEntryIds({ userId }),
      ]);
    } catch {
      // Fails closed like extraction: nothing is added without the forget redaction.
      return reply(503, { status: "rejected", code: "providerUnavailable" });
    }

    let added = 0;
    let skipped = 0;
    let failed = 0;
    const seen = new Set(existing);
    const queue = [];
    entries.forEach((entry, i) => {
      const text = texts[i].trim();
      if (!text || seen.has(entry.entryId)) {
        skipped += 1;
        return;
      }
      seen.add(entry.entryId);
      queue.push({ ...entry, text });
    });

    let next = 0;
    async function worker() {
      while (next < queue.length && timeLeft() > reserveMs) {
        const entry = queue[next];
        next += 1;
        try {
          await mem0.addTurn({ userId, ...entry });
          added += 1;
        } catch {
          failed += 1;
        }
      }
    }
    await Promise.all(Array.from({ length: Math.min(concurrency, queue.length) }, worker));
    const deferred = queue.length - next;
    return reply(200, { added, skipped, failed, deferred });
  };
}
