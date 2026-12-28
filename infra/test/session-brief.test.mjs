// LM-93: the brief under encryption. The Lambda writes the brief text and the
// opening line's audio from the app's request, saves nothing, and reads no text
// from the database. The app seals both and saves the ciphertext.
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";

import { createSessionBriefHandler } from "../lambda/close-session/brief.mjs";
import {
  briefPrompt,
  briefFromModel,
  writeSessionBriefFunction,
} from "../lambda/close-session/brief-prompts.mjs";

const fixture = JSON.parse(
  await readFile(new URL("./fixtures/close-session.just-talk.json", import.meta.url), "utf8"),
);
const notebookId = fixture.notebook.id;
const otherNotebookId = "11111111-2222-4333-8444-555555555555";
const clock = Date.parse("2026-10-23T21:05:00.000Z");
const endedAt = "2026-10-23T21:02:00.000Z";

const clone = (value) => structuredClone(value);
function redactWith(suppressed, text) {
  return suppressed.reduce((out, name) => out.replaceAll(name, "someone"), text);
}
const ok = (body) => ({ ok: true, status: 200, json: async () => clone(body) });
const status = (code, body = {}) => ({
  ok: code >= 200 && code < 300,
  status: code,
  json: async () => body,
});

const goodArgs = {
  focus: ["The Atlas demo on Thursday", "Getting Sunday runs back"],
  openingThread: "They said the Atlas demo is on Thursday and wanted to tell how it went.",
  openingLine: "Hey, good to hear from you. Did the Atlas demo go the way you hoped?",
};
const audioBase64 = Buffer.from("pcm-bytes-for-test").toString("base64");

const appTurns = fixture.turns.map((turn) => ({
  speaker: turn.speaker,
  text: turn.text,
  spokenAt: turn.spoken_at,
}));
const writeBody = (overrides = {}) => ({
  version: 3,
  turns: appTurns,
  previous: { focus: ["Moving boxes"], openingThread: "PREVIOUS-THREAD-MARKER" },
  followUps: ["How did the dentist visit go?"],
  questions: [{ name: "Project Atlas", questions: ["Who signs off on the demo?"] }],
  topEntities: [
    { name: "Maya", type: "person" },
    { name: "Project Atlas", type: "project" },
  ],
  standIns: [],
  sourceRevision: 7,
  ...overrides,
});

function requestEvent(body = writeBody(), overrides = {}) {
  return {
    headers: { authorization: "Bearer signed-user-token" },
    pathParameters: { notebookId },
    requestContext: { authorizer: { lambda: { userId: "user-123" } } },
    body: body === null ? null : JSON.stringify(body),
    ...overrides,
  };
}

/** A fake Supabase + Gemini (text and TTS) behind one fetch. Every database request is recorded. */
function world(overrides = {}) {
  const state = {
    notebook: { ...clone(fixture.notebook), ended_at: endedAt },
    storedBrief: null,
    modelArgs: clone(goodArgs),
    tts: { data: audioBase64, mimeType: "audio/L16;codec=pcm;rate=24000" },
    calls: [],
    db: [],
    providerCalls: [],
    logs: [],
    ...overrides.state,
  };
  const fetchImpl = async (input, init = {}) => {
    const url = new URL(String(input));
    const call = { url, init, body: init.body ? JSON.parse(init.body) : null };
    state.calls.push(call);
    if (url.hostname === "generativelanguage.googleapis.com") {
      state.providerCalls.push(call);
      if (url.pathname.includes("tts")) {
        const throttled = state.ttsStatuses?.shift();
        if (throttled) return { ok: false, status: throttled, json: async () => ({}) };
        const parts = state.tts ? [{ inlineData: state.tts }] : [{ text: "no audio" }];
        return ok({ candidates: [{ content: { parts } }] });
      }
      return ok({
        candidates: [
          {
            content: {
              parts: [{ functionCall: { name: "write_session_brief", args: state.modelArgs } }],
            },
          },
        ],
      });
    }
    state.db.push({ method: init.method ?? "GET", path: url.pathname, query: url.search });
    const path = url.pathname;
    if (overrides[path]) return overrides[path](call, state);
    if (path === "/rest/v1/notebooks") return ok(state.notebook ? [state.notebook] : []);
    if (path === "/rest/v1/session_briefs") return ok(state.storedBrief ? [state.storedBrief] : []);
    // The brief's input (the app's own text) is redacted for removed AND
    // forgotten names (PR #60, kinds of entity_suppressions) before the model
    // reads it; redact_forgotten_text alone leaves removed ones.
    // The speak step's slot check: the user's own names, as RLS shows them.
    if (path === "/rest/v1/entities") return ok(state.entityNames ?? [{ name: "Priya", aliases: [] }]);
    if (path === "/rest/v1/rpc/redact_suppressed_text" && init.method === "POST") {
      state.redactions ??= [];
      state.redactions.push(call);
      return ok(redactWith([...(state.forgotten ?? []), ...(state.removed ?? [])], call.body.p_text));
    }
    if (path === "/rest/v1/rpc/redact_forgotten_text") {
      state.legacyRedactions ??= [];
      state.legacyRedactions.push(call);
      return ok(redactWith(state.forgotten ?? [], call.body.p_text));
    }
    throw new Error(`unexpected database request ${init.method ?? "GET"} ${url}`);
  };
  const handle = createSessionBriefHandler({
    supabaseUrl: "https://example.supabase.co",
    publishableKey: "public-test-key",
    getPermanentCredential: async () => "permanent-test-key",
    fetchImpl,
    model: "gemini-2.5-flash",
    ttsModel: "gemini-2.5-flash-preview-tts",
    now: () => clock,
    sleep: async () => {},
    log: (fields) => state.logs.push(JSON.stringify(fields)),
    ...overrides.deps,
  });
  return { state, handle };
}

const parse = (response) => JSON.parse(response.body);
const textCalls = (state) =>
  state.providerCalls.filter((call) => !call.url.pathname.includes("tts"));
const ttsCalls = (state) => state.providerCalls.filter((call) => call.url.pathname.includes("tts"));

/** A write, then the speak request for the line the write returned. */
async function writeThenSpeak(w, line = goodArgs.openingLine, bodyOverrides = {}) {
  const written = parse(await w.handle(requestEvent(writeBody(bodyOverrides))));
  const spoken = await w.handle(
    requestEvent({ version: 3, speak: { openingLine: line, speakToken: written.speakToken } }),
  );
  return { written, spoken };
}

// ── LM-93: the Lambda saves nothing and reads no text ────────────────────

test("a write returns the brief text and saves nothing", async () => {
  const { state, handle } = world();
  const response = await handle(requestEvent());
  assert.equal(response.statusCode, 200);
  const { speakToken, ...body } = parse(response);
  assert.equal(typeof speakToken, "string");
  assert.deepEqual(body, { status: "ready", brief: goodArgs, sourceRevision: 7 });
  assert.equal(textCalls(state).length, 1);
  assert.equal(ttsCalls(state).length, 0, "the write makes no speech call");
  // Reads only, plus the one read-only redaction function over the app's own
  // text (PR #60). No save, no other function.
  for (const entry of state.db) {
    if (entry.path === "/rest/v1/rpc/redact_suppressed_text") continue;
    assert.equal(entry.method, "GET");
    assert.equal(entry.path.includes("/rpc/"), false, "no other database function is called");
  }
});

test("a write and a speak together touch only the notebook's flags and the stored brief's revision columns", async () => {
  const w = world();
  const { spoken } = await writeThenSpeak(w);
  assert.equal(spoken.statusCode, 200);
  const touched = new Set(w.state.db.map((entry) => `${entry.method} ${entry.path}`));
  assert.deepEqual([...touched].sort(), [
    "GET /rest/v1/notebooks",
    "GET /rest/v1/session_briefs",
    "POST /rest/v1/rpc/redact_suppressed_text",
  ]);
  const read = w.state.db.filter((entry) => entry.path === "/rest/v1/session_briefs");
  for (const entry of read) {
    const columns = new URLSearchParams(entry.query).get("select");
    assert.equal(columns, "source_notebook_id,source_revision,created_at", "no brief text, no audio");
  }
});

test("the transcript, follow-ups, questions and the previous brief come from the request", async () => {
  const { state, handle } = world();
  await handle(requestEvent());
  assert.equal(state.db.some((entry) => /conversation_turns|follow_ups|entities/.test(entry.path)), false);
  const message = textCalls(state)[0].body.contents[0].parts[0].text;
  assert.match(message, /PREVIOUS-THREAD-MARKER/);
  assert.match(message, /How did the dentist visit go\?/);
  assert.match(message, /Who signs off on the demo\?/);
  assert.match(message, /Project Atlas/);
  assert.match(message, /^You: Honestly it's been a lot\./m);
});

test("the speak step returns audio and the line, and saves nothing", async () => {
  const w = world();
  const { spoken } = await writeThenSpeak(w);
  assert.deepEqual(parse(spoken), {
    status: "ready",
    audioBase64,
    sampleRate: 24000,
    openingLine: goodArgs.openingLine,
    sourceRevision: 7,
  });
  assert.equal(ttsCalls(w.state).length, 1);
  // Reads only, besides the write's read-only redaction call (PR #60).
  assert.equal(
    w.state.db.every((entry) => entry.method === "GET" || entry.path === "/rest/v1/rpc/redact_suppressed_text"),
    true,
  );
});

test("the real opening line, with the user's real name, is sent to the TTS model (decided 2026-12-12)", async () => {
  const w = world({ state: { modelArgs: { ...goodArgs, openingLine: "Hey, how is Anika's move going?" } } });
  const { spoken } = await writeThenSpeak(w, "Hey, how is Priya's move going?", { standIns: ["Anika"] });
  assert.equal(spoken.statusCode, 200);
  const tts = ttsCalls(w.state)[0];
  assert.match(tts.body.contents[0].parts[0].text, /Priya's move/);
});

test("a slot is limited to names RLS still shows: an unknown name is refused, nothing spoken", async () => {
  const w = world({
    state: { modelArgs: { ...goodArgs, openingLine: "Hey, how is Anika's move going?" }, entityNames: [] },
  });
  const { spoken } = await writeThenSpeak(w, "Hey, how is Priya's move going?", { standIns: ["Anika"] });
  assert.equal(spoken.statusCode, 403);
  assert.equal(ttsCalls(w.state).length, 0);
});

test("the spoken line is redacted first: one naming a forgotten person is unchanged, not spoken", async () => {
  const w = world({
    state: { modelArgs: { ...goodArgs, openingLine: "Hey, how is Anika's move going?" }, forgotten: ["Priya"] },
  });
  const { spoken } = await writeThenSpeak(w, "Hey, how is Priya's move going?", { standIns: ["Anika"] });
  assert.deepEqual(parse(spoken), { status: "unchanged" });
  assert.equal(ttsCalls(w.state).length, 0);
  assert.equal(w.state.redactions.length, 2, "the write's input and the spoken line");
});

test("the old shapes (no version, version 2) are refused: they read the database and saved plaintext", async () => {
  for (const body of [null, {}, { ...writeBody(), version: 2 }, { version: 2, speak: { openingLine: "x", speakToken: "t" } }]) {
    const { state, handle } = world();
    const response = await handle(requestEvent(body));
    assert.equal(response.statusCode, 400, JSON.stringify(body));
    assert.equal(state.calls.length, 0);
  }
});

test("a write without the revision the app read is refused", async () => {
  const { state, handle } = world();
  const response = await handle(requestEvent(writeBody({ sourceRevision: undefined })));
  assert.equal(response.statusCode, 400);
  assert.equal(state.calls.length, 0);
});

// ── access and the unchanged checks ──────────────────────────────────────

test("every Supabase call is made as the user", async () => {
  const w = world();
  await writeThenSpeak(w);
  const db = w.state.calls.filter((call) => call.url.hostname === "example.supabase.co");
  assert.ok(db.length >= 2);
  for (const call of db) {
    assert.equal(call.init.headers.authorization, "Bearer signed-user-token");
    assert.equal(call.init.headers.apikey, "public-test-key");
  }
});

test("401 without the authorizer's user, 400 for a bad notebook id, 404 when hidden", async () => {
  const w = world();
  assert.equal((await w.handle(requestEvent(writeBody(), { requestContext: {} }))).statusCode, 401);
  assert.equal(
    (await w.handle(requestEvent(writeBody(), { pathParameters: { notebookId: "nope" } }))).statusCode,
    400,
  );
  assert.equal(w.state.calls.length, 0);
  const hidden = world({ state: { notebook: null } });
  assert.equal((await hidden.handle(requestEvent())).statusCode, 404);
  assert.equal(hidden.state.providerCalls.length, 0);
});

test("a brief already stored at this notebook's revision (or a later one) is unchanged: no model call", async () => {
  for (const source_revision of [7, 9]) {
    const { state, handle } = world({
      state: { storedBrief: { source_notebook_id: notebookId, source_revision, created_at: "2026-10-23T21:03:00.000Z" } },
    });
    const response = await handle(requestEvent());
    assert.deepEqual(parse(response), { status: "unchanged" });
    assert.equal(state.providerCalls.length, 0);
  }
});

test("a stored brief at an older revision of this notebook is rewritten", async () => {
  const { state, handle } = world({
    state: { storedBrief: { source_notebook_id: notebookId, source_revision: 3, created_at: "2026-10-23T21:01:00.000Z" } },
  });
  assert.equal(parse(await handle(requestEvent())).status, "ready");
  assert.equal(textCalls(state).length, 1);
});

test("a brief written after this notebook ended is newer: unchanged, no model call", async () => {
  const { state, handle } = world({
    state: { storedBrief: { source_notebook_id: otherNotebookId, source_revision: 1, created_at: "2026-10-23T21:04:00.000Z" } },
  });
  assert.deepEqual(parse(await handle(requestEvent())), { status: "unchanged" });
  assert.equal(state.providerCalls.length, 0);
});

test("a different notebook's brief written before this one ended is replaced", async () => {
  const { state, handle } = world({
    state: { storedBrief: { source_notebook_id: otherNotebookId, source_revision: 1, created_at: "2026-10-23T20:00:00.000Z" } },
  });
  assert.equal(parse(await handle(requestEvent())).status, "ready");
  assert.equal(textCalls(state).length, 1);
});

test("a notebook auto-forget has trimmed leaves the brief alone: no model call", async () => {
  const { state, handle } = world({
    state: { notebook: { ...fixture.notebook, ended_at: endedAt, transcript_forgotten_at: "2026-10-23T22:00:00Z" } },
  });
  assert.deepEqual(parse(await handle(requestEvent())), { status: "unchanged" });
  assert.equal(state.providerCalls.length, 0);
});

test("the speak step re-checks a newer brief before speaking", async () => {
  const w = world();
  const written = parse(await w.handle(requestEvent()));
  w.state.storedBrief = { source_notebook_id: otherNotebookId, source_revision: 1, created_at: "2026-10-23T21:04:00.000Z" };
  const spoken = await w.handle(
    requestEvent({ version: 3, speak: { openingLine: goodArgs.openingLine, speakToken: written.speakToken } }),
  );
  assert.deepEqual(parse(spoken), { status: "unchanged" });
  assert.equal(ttsCalls(w.state).length, 0);
});

test("no user turns gives 422 and no model call", async () => {
  const { state, handle } = world();
  const turns = [{ speaker: "assistant", text: "Hi" }, { speaker: "user", text: "[omitted]" }];
  const response = await handle(requestEvent(writeBody({ turns })));
  assert.equal(response.statusCode, 422);
  assert.equal(state.providerCalls.length, 0);
});

test("other modes give 501", async () => {
  const { state, handle } = world({
    state: { notebook: { ...fixture.notebook, conversation_mode: "weekly_debrief", ended_at: endedAt } },
  });
  assert.equal((await handle(requestEvent())).statusCode, 501);
  assert.equal(state.providerCalls.length, 0);
});

// ── the model and speech calls ───────────────────────────────────────────

test("an empty openingLine is an invalid provider response", async () => {
  const { handle } = world({ state: { modelArgs: { ...goodArgs, openingLine: "" } } });
  assert.equal((await handle(requestEvent())).statusCode, 502);
});

test("no safe thread: a greeting with an empty openingThread is returned", async () => {
  const { handle } = world({ state: { modelArgs: { ...goodArgs, openingThread: "" } } });
  const body = parse(await handle(requestEvent()));
  assert.equal(body.brief.openingThread, "");
});

test("the speak step without audio is an invalid provider response", async () => {
  const w = world({ state: { tts: null } });
  const { spoken } = await writeThenSpeak(w);
  assert.equal(spoken.statusCode, 502);
});

test("the sample rate comes from the audio's mime type", async () => {
  const w = world({ state: { tts: { data: audioBase64, mimeType: "audio/L16;codec=pcm;rate=16000" } } });
  const { spoken } = await writeThenSpeak(w);
  assert.equal(parse(spoken).sampleRate, 16000);
});

test("an overlong line is clamped to 160", async () => {
  const long = `Hey ${"word ".repeat(80)}?`;
  const { handle } = world({ state: { modelArgs: { ...goodArgs, openingLine: long } } });
  const body = parse(await handle(requestEvent()));
  assert.ok([...body.brief.openingLine].length <= 160);
});

test("the model call is forced, deterministic, and uses briefPrompt", async () => {
  const { state, handle } = world();
  await handle(requestEvent());
  const call = textCalls(state)[0];
  assert.match(call.url.pathname, /gemini-2\.5-flash:generateContent$/);
  assert.equal(call.init.headers["x-goog-api-key"], "permanent-test-key");
  assert.equal(call.body.system_instruction.parts[0].text, briefPrompt);
  assert.deepEqual(call.body.tool_config.function_calling_config, {
    mode: "ANY",
    allowed_function_names: ["write_session_brief"],
  });
  assert.deepEqual(call.body.generationConfig, {
    temperature: 0,
    thinkingConfig: { thinkingBudget: 0 },
  });
});

test("the model is told the conversation's date", async () => {
  const { state, handle } = world();
  await handle(requestEvent());
  const message = textCalls(state)[0].body.contents[0].parts[0].text;
  assert.match(
    message,
    /^CONVERSATION DATE: \d{4}-\d{2}-\d{2} \((Mon|Tues|Wednes|Thurs|Fri|Satur|Sun)day\)$/m,
  );
});

test("a rate-limited TTS call backs off for seconds, then speaks", async () => {
  const sleeps = [];
  const w = world({ state: { ttsStatuses: [429] }, deps: { sleep: async (ms) => sleeps.push(ms) } });
  const { spoken } = await writeThenSpeak(w);
  assert.equal(spoken.statusCode, 200);
  assert.equal(ttsCalls(w.state).length, 2);
  assert.deepEqual(sleeps, [2000]);
  assert.equal(JSON.parse(w.state.logs.at(-1)).ttsCalls, 2);
});

test("TTS still rate-limited after its retries: 429, logged as the TTS call", async () => {
  const sleeps = [];
  const w = world({ state: { ttsStatuses: [429, 429, 429, 429] }, deps: { sleep: async (ms) => sleeps.push(ms) } });
  const { spoken } = await writeThenSpeak(w);
  assert.equal(spoken.statusCode, 429);
  assert.equal(parse(spoken).code, "rateLimited");
  assert.deepEqual(sleeps, [2000, 4000, 8000]);
  assert.equal(JSON.parse(w.state.logs.at(-1)).rateLimitedBy, "tts");
});

test("TTS request: the TTS model, voice Aoede, audio only", async () => {
  const w = world();
  await writeThenSpeak(w);
  const call = ttsCalls(w.state)[0];
  assert.match(call.url.pathname, /gemini-2\.5-flash-preview-tts:generateContent$/);
  assert.equal(
    call.body.contents[0].parts[0].text,
    `Say warmly, unhurried and natural, like a friend catching up: ${goodArgs.openingLine}`,
  );
  assert.deepEqual(call.body.generationConfig.responseModalities, ["AUDIO"]);
  assert.equal(
    call.body.generationConfig.speechConfig.voiceConfig.prebuiltVoiceConfig.voiceName,
    "Aoede",
  );
});

test("log lines carry ids and counts, never text", async () => {
  const w = world();
  await writeThenSpeak(w);
  assert.equal(w.state.logs.length, 2);
  for (const line of w.state.logs) {
    const fields = JSON.parse(line);
    assert.equal(fields.event, "brief");
    assert.equal(fields.notebookId, notebookId);
    assert.equal(fields.statusCode, 200);
    for (const secret of [
      "Atlas",
      "Maya",
      goodArgs.openingLine,
      goodArgs.openingThread,
      goodArgs.focus[0],
      "Honestly",
      "PREVIOUS-THREAD-MARKER",
      "speakToken",
    ]) {
      assert.ok(!line.includes(secret), `log leaked "${secret}"`);
    }
  }
});

// ── prompt and parsing unit tests ────────────────────────────────────────

test("the prompt and schema allow an empty openingThread for no safe thread", () => {
  assert.match(briefPrompt, /leave openingThread empty/);
  assert.match(briefPrompt, /Never invent a thread/);
  const thread = writeSessionBriefFunction().parameters.properties.openingThread;
  assert.equal(thread.minLength, undefined);
  assert.match(thread.description, /Empty \(""\) when the line asks nothing specific/);
});

test("the prompt never re-asks the last opening thread, and drops one the person declined", () => {
  assert.match(briefPrompt, /Never ask the previous brief's opening thread again unless the person brought it up again themselves/);
  assert.match(briefPrompt, /keep it out of the opening line and out of focus until they raise it again/);
});

test("the opening makes room for now: a topic only for unfinished news", () => {
  assert.match(briefPrompt, /does not carry on the conversation that just ended/);
  assert.match(briefPrompt, /Answering Lumen's question about it is not bringing it up/);
  assert.match(briefPrompt, /Say it differently from the greeting/);
});

test("briefPrompt carries the opener copy rules", () => {
  for (const phrase of [
    "one thread",
    "unfinished news",
    "never",
    "I remember",
    "painful",
    "follow up",
    "hours or weeks later",
    "either way",
    "conversation that just ended",
  ]) {
    assert.ok(briefPrompt.includes(phrase), `missing "${phrase}"`);
  }
});

test("example opening lines: one or two questions, no day names, nothing that assumes it already happened", () => {
  const examples = [...briefPrompt.matchAll(/"(Hey[^"]*)"/g)].map((match) => match[1]);
  assert.ok(examples.length >= 2, "expected example opening lines in the prompt");
  for (const example of examples) {
    const questions = example.split("?").length - 1;
    assert.ok(questions >= 1 && questions <= 2, `expected 1–2 questions: ${example}`);
    assert.doesNotMatch(
      example,
      /(Mon|Tues|Wednes|Thurs|Fri|Satur|Sun)day|tomorrow|tonight/i,
      example,
    );
    assert.doesNotMatch(example, /\bhow did\b|\bdid (the|your)\b.*\bgo\b/i, example);
  }
});

test("briefFromModel cleans and bounds the fields", () => {
  assert.equal(briefFromModel(null), null);
  assert.equal(briefFromModel({ ...goodArgs, focus: [] }), null);
  assert.equal(briefFromModel({ ...goodArgs, openingLine: "" }), null);
  assert.equal(briefFromModel({ ...goodArgs, focus: ["  "] }), null);
  assert.deepEqual(briefFromModel({ ...goodArgs, openingThread: "  " }), {
    ...goodArgs,
    openingThread: "",
  });
  const brief = briefFromModel({
    ...goodArgs,
    focus: ["a", "b", "c", "d", "e", "", "x".repeat(300)],
  });
  assert.equal(brief.focus.length, 4);
  const long = briefFromModel({ ...goodArgs, focus: ["x".repeat(300)] });
  assert.ok([...long.focus[0]].length <= 140);
});

// ── PR #60: a removed or forgotten name never reaches the model ─────────
// Under LM-93 the phone sends the opened transcript; the Lambda still runs
// every text the model reads through redact_suppressed_text, fail-closed.

test("the app's text is redacted by one user-token call before the model sees it", async () => {
  const { state, handle } = world({ state: { forgotten: ["Atlas"] } });
  await handle(requestEvent());
  assert.equal(state.redactions.length, 1);
  assert.equal(state.redactions[0].init.headers.authorization, "Bearer signed-user-token");
  const text = JSON.stringify(textCalls(state)[0].body);
  assert.ok(text.includes("someone"));
  assert.ok(!text.includes("Atlas demo is"));
});

test("if redaction fails the model is never called", async () => {
  const { state, handle } = world({
    "/rest/v1/rpc/redact_suppressed_text": () => status(500),
  });
  const response = await handle(requestEvent());
  assert.equal(response.statusCode, 503);
  assert.equal(state.providerCalls.length, 0);
});

test("if redaction answers malformed the model is never called", async () => {
  const { state, handle } = world({
    "/rest/v1/rpc/redact_suppressed_text": () => ok({ not: "text" }),
  });
  const response = await handle(requestEvent());
  assert.equal(response.statusCode, 503);
  assert.equal(state.providerCalls.length, 0);
});

// ── Forget and Remove: the brief's input never carries the name ──────────

const modelInput = (state) =>
  JSON.stringify(textCalls(state).map((call) => call.body.contents));

// What a phone that missed a suppression (a Forget on another phone, an
// unfinished Forget, a plain Remove) would still send.
const deletionBody = () =>
  writeBody({
    turns: [
      { speaker: "user", spokenAt: "2026-10-23T20:50:00.000Z",
        text: "Lunch with Dana Whitfield, she may move to Oslo. Also building Wren Box for Otto." },
      { speaker: "assistant", spokenAt: "2026-10-23T20:51:00.000Z",
        text: "How is Dana Whitfield doing? And Wren Box?" },
      { speaker: "user", spokenAt: "2026-10-23T20:52:00.000Z",
        text: "Otto's soccer team won on Sunday." },
    ],
    followUps: ["Did Dana Whitfield decide on Oslo?", "How is Otto?"],
    questions: [
      { name: "Dana Whitfield", questions: ["Is Dana Whitfield happy?"] },
      { name: "Otto", questions: ["Who coaches Otto's team?"] },
    ],
    topEntities: [
      { name: "Dana Whitfield", type: "person" },
      { name: "Wren Box", type: "project" },
      { name: "Otto", type: "person" },
    ],
    previous: {
      focus: ["Dana Whitfield and Oslo", "Wren Box for Otto"],
      openingThread: "Dana Whitfield is thinking about Oslo.",
    },
  });

test("forgotten person: neither the transcript, lists nor previous brief reach the model with the name", async () => {
  const { state, handle } = world({ state: { forgotten: ["Dana Whitfield"] } });
  const response = await handle(requestEvent(deletionBody()));
  assert.equal(response.statusCode, 200);
  const input = modelInput(state);
  assert.ok(!input.includes("Dana Whitfield"), "name reached the model");
  assert.ok(input.includes("Otto"), "an unrelated entity must still appear");
  assert.ok(input.includes("Wren Box"), "a different, kept project must still appear");
});

test("removed project: its name never reaches the model, an unrelated entity does", async () => {
  const { state, handle } = world({ state: { removed: ["Wren Box"] } });
  const response = await handle(requestEvent(deletionBody()));
  assert.equal(response.statusCode, 200);
  const input = modelInput(state);
  assert.ok(!input.includes("Wren Box"), "removed project reached the model");
  assert.ok(input.includes("Otto"), "an unrelated entity must still appear");
  assert.ok(input.includes("Dana Whitfield"), "a kept person must still appear");
});

test("the brief is written from redacted input in one redaction call, and saved by no one here", async () => {
  const { state, handle } = world({ state: { forgotten: ["Dana Whitfield"], removed: ["Wren Box"] } });
  const response = await handle(requestEvent(deletionBody()));
  assert.equal(response.statusCode, 200);
  assert.equal(state.redactions.length, 1);
  assert.equal(state.legacyRedactions, undefined);
  assert.equal(state.db.some((entry) => entry.path.includes("save_session_brief")), false);
});
