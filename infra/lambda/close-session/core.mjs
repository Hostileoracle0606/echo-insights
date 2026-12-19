import { guardHandler, safeLog } from "./safe-log.mjs";
import { effectiveRevision, parseCloseRequest, readBody } from "./client-input.mjs";
import { briefRedaction, redactTexts } from "./redact.mjs";
import { buildJustTalkMessage, justTalkPrompt, writeSessionCardFunction } from "./prompts.mjs";
import {
  buildTranscript,
  justTalkFromModel,
  limits,
  rememberItems,
  validateQuotes,
} from "./validate.mjs";

// Lambda's own timeout is 30 s. Stop starting new work well before it, so a
// slow provider ends in a clean 503 instead of a killed invocation.
const defaultDeadlineMs = 27_000;
const supabaseTimeoutMs = 5_000;
const providerTimeoutMs = 7_000;
// Waits between attempts: three attempts, 0.5 s then 1 s apart.
const defaultRetryDelaysMs = [500, 1000];

export function jsonResponse(statusCode, body) {
  return {
    statusCode,
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  };
}

export const rejected = (statusCode, code) =>
  jsonResponse(statusCode, { status: "rejected", code });

export class Rejection extends Error {
  constructor(statusCode, code) {
    super(code);
    this.response = rejected(statusCode, code);
  }
}

export function authorizedUserId(event) {
  const value = event?.requestContext?.authorizer?.lambda?.userId;
  return typeof value === "string" && value.length > 0 ? value : null;
}

export function bearerAuthorization(headers = {}) {
  const value = headers.authorization ?? headers.Authorization;
  return typeof value === "string" && /^Bearer\s+\S+/i.test(value) ? value : null;
}

export function notebookIdFrom(event) {
  const value = event?.pathParameters?.notebookId;
  return typeof value === "string" &&
    /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(value)
    ? value
    : null;
}

// The only database function a Lambda may call: PR #60's read-only (STABLE)
// redactor, over the card's and the brief's input and the spoken line. It
// returns the text with removed and forgotten names replaced and writes
// nothing.
const readOnlyFunctions = new Set(["redact_suppressed_text"]);

/**
 * Supabase REST as the signed-in user, READ ONLY (LM-93): there is no way to
 * write through it. It is used for the notebook's own flags (revision, mode,
 * auto-forget timestamp, ended_at) and the brief's "already stored" columns,
 * never for turns, entities, cards or briefs; and for the read-only redaction
 * functions above, over text the app sent. RLS decides what is visible. The
 * card and the brief are saved by the app, as ciphertext, through the
 * save_*_enc functions.
 */
export function supabaseClient({ supabaseUrl, publishableKey, authorization, fetchImpl }) {
  async function send(url, init = { method: "GET" }) {
    let response;
    try {
      response = await fetchImpl(url, {
        ...init,
        headers: {
          accept: "application/json",
          apikey: publishableKey,
          authorization,
          ...init.headers,
        },
        signal: AbortSignal.timeout(supabaseTimeoutMs),
      });
    } catch {
      throw new Rejection(503, "providerUnavailable");
    }
    if (response.status === 401 || response.status === 403) {
      throw new Rejection(401, "unauthorized");
    }
    if (!response.ok) throw new Rejection(503, "providerUnavailable");
    try {
      return await response.json();
    } catch {
      throw new Rejection(503, "providerUnavailable");
    }
  }

  return {
    select(table, params) {
      const url = new URL(`/rest/v1/${table}`, supabaseUrl);
      for (const [key, value] of Object.entries(params)) url.searchParams.set(key, value);
      return send(url);
    },
    rpc(name, body) {
      if (!readOnlyFunctions.has(name)) throw new Error(`function ${name} is not allowed`);
      return send(new URL(`/rest/v1/rpc/${name}`, supabaseUrl), {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify(body),
      });
    },
  };
}

export function functionArgs(payload, name) {
  const parts = payload?.candidates?.[0]?.content?.parts;
  if (!Array.isArray(parts)) return null;
  for (const part of parts) {
    if (part?.functionCall?.name === name) return part.functionCall.args ?? null;
  }
  return null;
}

/**
 * One Gemini generateContent call with retries on network errors and 429,
 * inside the Lambda's deadline. Shared by the closing card and the session
 * brief (text model and TTS model alike). [retryDelaysMs] are the waits
 * between attempts, so it makes one more attempt than it has delays.
 */
export async function callGemini({
  fetchImpl,
  credential,
  model,
  body,
  startedAt,
  deadlineMs,
  now,
  sleep,
  metrics,
  retryDelaysMs = defaultRetryDelaysMs,
}) {
  const attempts = retryDelaysMs.length + 1;
  // What the last attempt hit, so running out of time after a 429 still
  // reports the rate limit rather than a generic outage.
  let lastFailure = null;
  for (let attempt = 0; attempt < attempts; attempt += 1) {
    // Leave room to answer the app after the model replies.
    if (now() - startedAt + providerTimeoutMs + supabaseTimeoutMs > deadlineMs) {
      throw lastFailure ?? new Rejection(503, "providerUnavailable");
    }
    metrics.modelCalls += 1;
    let response;
    try {
      response = await fetchImpl(
        `https://generativelanguage.googleapis.com/v1beta/models/${model}:generateContent`,
        {
          method: "POST",
          headers: { "content-type": "application/json", "x-goog-api-key": credential },
          body: JSON.stringify(body),
          signal: AbortSignal.timeout(providerTimeoutMs),
        },
      );
    } catch {
      lastFailure = new Rejection(503, "providerUnavailable");
      if (attempt < attempts - 1) {
        await sleep(retryDelaysMs[attempt]);
        continue;
      }
      throw lastFailure;
    }
    if (response.status === 429) {
      lastFailure = new Rejection(429, "rateLimited");
      if (attempt < attempts - 1) {
        await sleep(retryDelaysMs[attempt]);
        continue;
      }
      throw lastFailure;
    }
    if (!response.ok) throw new Rejection(503, "providerUnavailable");
    try {
      return await response.json();
    } catch {
      throw new Rejection(502, "invalidProviderResponse");
    }
  }
  throw new Rejection(503, "providerUnavailable");
}

export function createCloseSessionHandler({
  supabaseUrl,
  publishableKey,
  getPermanentCredential,
  fetchImpl,
  model = "gemini-2.5-flash",
  now = () => Date.now(),
  sleep = (milliseconds) => new Promise((resolve) => setTimeout(resolve, milliseconds)),
  // Ids, counts and latency only: never transcript, title, summary or notes.
  log = (fields) => safeLog("close-session", fields),
  deadlineMs = defaultDeadlineMs,
}) {
  async function callModel({ startedAt, providerBody, metrics }) {
    let credential;
    try {
      credential = (await getPermanentCredential()).trim();
      if (!credential) throw new Error("Gemini credential is empty");
    } catch {
      throw new Rejection(503, "providerUnavailable");
    }
    return callGemini({
      fetchImpl,
      credential,
      model,
      body: providerBody,
      startedAt,
      deadlineMs,
      now,
      sleep,
      metrics,
    });
  }

  // The card for one conversation, from what the app sent (LM-93): the
  // transcript with names swapped and forgotten names already redacted, and
  // the entities it may remember. Nothing is saved: the card goes back as
  // text for the app to seal. The turns and the candidate names go through
  // redact_suppressed_text first (PR #60, fail-closed), as the brief's input
  // does: a name the phone missed (a Forget on another phone, an unfinished
  // Forget, a Remove) never reaches the model, and its candidate is dropped.
  async function generateJustTalk({ db, notebook, startedAt, metrics, request }) {
    const offeredCandidates = request.candidates.slice(0, limits.remember);
    const redacted = await redactTexts(
      db,
      [...request.turns.map((turn) => turn.text), ...offeredCandidates.map((item) => item.name)],
      briefRedaction,
    );
    const turns = request.turns.map((turn, index) => ({ ...turn, text: redacted[index] }));
    const kept = offeredCandidates.filter(
      (item, index) => redacted[request.turns.length + index] === item.name,
    );
    metrics.suppressedCandidates = offeredCandidates.length - kept.length;
    // A turn the app could not swap safely arrives as "[omitted]": it says
    // nothing, so a conversation of only those has nothing to summarize.
    const userTurns = turns.filter(
      (turn) => turn.speaker === "user" && turn.text.trim() && turn.text.trim() !== "[omitted]",
    );
    metrics.turns = turns.length;
    metrics.userTurns = userTurns.length;
    // Nothing the user said means nothing to write that wouldn't be invented.
    if (userTurns.length === 0) throw new Rejection(422, "nothingToSummarize");

    const candidates = kept;
    metrics.candidates = candidates.length;

    const transcript = buildTranscript(turns);
    metrics.transcriptChars = transcript.text.length;
    metrics.transcriptTrimmed = transcript.trimmed;

    // What the model is offered: a short alias per candidate and the app's
    // stand-in name. The alias goes back to the app's key afterwards.
    const offered = candidates.map((item, index) => ({
      ...item,
      entityId: `e${index + 1}`,
    }));
    const candidateIds = offered.map((item) => item.entityId);
    const payload = await callModel({
      startedAt,
      metrics,
      providerBody: {
        system_instruction: { parts: [{ text: justTalkPrompt }] },
        contents: [
          {
            role: "user",
            parts: [
              {
                text: buildJustTalkMessage({
                  transcript: transcript.text,
                  trimmed: transcript.trimmed,
                  candidates: offered,
                }),
              },
            ],
          },
        ],
        tools: [{ function_declarations: [writeSessionCardFunction(candidateIds)] }],
        tool_config: {
          function_calling_config: { mode: "ANY", allowed_function_names: ["write_session_card"] },
        },
        generationConfig: { temperature: 0, thinkingConfig: { thinkingBudget: 0 } },
      },
    });
    const fields = justTalkFromModel(functionArgs(payload, "write_session_card"), offered);
    if (!fields) throw new Rejection(502, "invalidProviderResponse");
    const keys = new Map(offered.map((item) => [item.entityId, item.key]));
    fields.entityNotes = new Map(
      [...fields.entityNotes].map(([alias, note]) => [keys.get(alias), note]),
    );
    metrics.notes = fields.notes.length;
    metrics.entityNotes = fields.entityNotes.size;

    // The remember list is named by the app's entity key (never the entity's
    // id, which is the real name's slug) and carries the stand-in name; the
    // app puts its own ids and real names back before it seals the card.
    const remember = rememberItems(
      candidates.map((item) => ({
        entityId: item.key,
        name: item.name,
        type: item.type,
        isNew: item.isNew,
      })),
      fields.entityNotes,
    );
    return validateQuotes(
      {
        version: 1,
        notebookId: notebook.id,
        conversationMode: "just_talk",
        sourceRevision: effectiveRevision(notebook.revision, request.sourceRevision),
        generatedAt: new Date(now()).toISOString(),
        title: fields.title,
        summary: fields.summary,
        remember,
        notes: fields.notes,
      },
      userTurns,
    );
  }

  // LM-36 adds weekly_debrief, session_prep, first_session and what_landed.
  const generators = { just_talk: generateJustTalk };

  // The one database read: the notebook's own flags (revision, mode and the
  // auto-forget timestamp). None of it is text. RLS makes another user's
  // notebook a 404.
  async function closeOnce({ db, notebookId, startedAt, metrics, request }) {
    const notebooks = await db.select("notebooks", {
      select: "id,revision,conversation_mode,transcript_forgotten_at",
      id: `eq.${notebookId}`,
      limit: "1",
    });
    if (!Array.isArray(notebooks) || notebooks.length === 0) {
      throw new Rejection(404, "notFound");
    }
    const notebook = notebooks[0];
    metrics.mode = notebook.conversation_mode;
    metrics.revision = Number(notebook.revision);

    // Auto-forget removed some of this conversation's turns. What is left is a
    // fragment, so never write a card from it: the app keeps the card Lumen
    // already has (it is the only one who can read it).
    if (notebook.transcript_forgotten_at) {
      metrics.forgotten = true;
      return jsonResponse(200, { status: "unchanged" });
    }

    const generate = generators[notebook.conversation_mode];
    if (!generate) throw new Rejection(501, "notImplemented");

    const card = await generate({ db, notebook, startedAt, metrics, request });
    return jsonResponse(200, { status: "ready", card });
  }

  async function handle(event) {
    const startedAt = now();
    const userId = authorizedUserId(event);
    if (!userId) return rejected(401, "unauthorized");
    const authorization = bearerAuthorization(event?.headers);
    if (!authorization) return rejected(401, "unauthorized");
    const notebookId = notebookIdFrom(event);
    if (!notebookId) return rejected(400, "invalidRequest");

    const request = parseCloseRequest(readBody(event));
    if (!request) return rejected(400, "invalidRequest");

    const db = supabaseClient({ supabaseUrl, publishableKey, authorization, fetchImpl });
    const metrics = {
      modelCalls: 0,
      version: request.version,
      ...(request.draft ? { draft: true } : {}),
    };
    let response;
    try {
      response = await closeOnce({ db, notebookId, startedAt, metrics, request });
    } catch (error) {
      response = error instanceof Rejection ? error.response : rejected(503, "providerUnavailable");
    }

    log({
      event: "close",
      notebookId,
      userId,
      statusCode: response.statusCode,
      code: response.statusCode === 200 ? undefined : JSON.parse(response.body).code,
      latencyMs: now() - startedAt,
      ...metrics,
    });
    return response;
  }

  return guardHandler("close-session", handle, () => rejected(503, "providerUnavailable"), log);
}
