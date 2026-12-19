// LM-93: close-session under encryption. The Lambda takes the app's text from
// the request, calls Gemini, and returns plain card text. It writes nothing to
// the database and reads no turns, entities, cards or briefs from it.
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFile } from "node:fs/promises";
import test from "node:test";

import { createCloseSessionHandler, supabaseClient } from "../lambda/close-session/core.mjs";
import { justTalkPrompt, writeSessionCardFunction } from "../lambda/close-session/prompts.mjs";
import {
  buildTranscript,
  cleanText,
  justTalkFromModel,
  limits,
  validateQuotes,
} from "../lambda/close-session/validate.mjs";
import { validate } from "./support/json-schema.mjs";

const fixture = JSON.parse(
  await readFile(new URL("./fixtures/close-session.just-talk.json", import.meta.url), "utf8"),
);
const schema = JSON.parse(
  await readFile(new URL("../../contracts/session-card-v1.schema.json", import.meta.url), "utf8"),
);
const notebookId = fixture.notebook.id;
const clock = Date.parse("2026-10-23T21:05:00.000Z");

const clone = (value) => structuredClone(value);
const ok = (body) => ({ ok: true, status: 200, json: async () => clone(body) });
const status = (code, body = {}) => ({
  ok: code >= 200 && code < 300,
  status: code,
  json: async () => body,
});

const keyOf = (id) => createHash("sha256").update(`${notebookId}:${id}`).digest("hex");

// The names the app sends are stand-ins: Maya is "Anika" on the wire.
const standIn = { maya: "Anika", project_atlas: "Project Atlas", running: "running" };
const appTurns = fixture.turns.map((turn) => ({
  speaker: turn.speaker,
  text: turn.text.replaceAll("Maya", "Anika"),
  spokenAt: turn.spoken_at,
}));
const appCandidates = [
  { key: keyOf("maya"), name: "Anika", type: "person", isNew: false },
  { key: keyOf("project_atlas"), name: "Project Atlas", type: "project", isNew: false },
  { key: keyOf("running"), name: "running", type: "activity", isNew: true },
];
const v3Body = (overrides = {}) => ({
  version: 3,
  turns: appTurns,
  candidates: appCandidates,
  sourceRevision: 7,
  ...overrides,
});

function requestEvent(body = v3Body(), overrides = {}) {
  return {
    headers: { authorization: "Bearer signed-user-token" },
    pathParameters: { notebookId },
    requestContext: { authorizer: { lambda: { userId: "user-123" } } },
    body: body === null ? null : JSON.stringify(body),
    ...overrides,
  };
}

// The model sees aliases e1, e2, e3; the fixture's args name entities by id.
const modelArgs = {
  ...clone(fixture.modelArgs),
  entityNotes: [
    { entityId: "e1", note: "Moving to Brooklyn next month; you're helping her pack." },
    { entityId: "e2", note: "Demo on Thursday; the data pipeline is what's left." },
    { entityId: "e3", note: "You want your Sunday runs back after the demo." },
  ],
};

/**
 * A fake Supabase + Gemini behind one fetch. EVERY database request is
 * recorded in state.db; the card tests assert on it.
 */
function world(overrides = {}) {
  const state = {
    notebook: clone(fixture.notebook),
    modelArgs: clone(modelArgs),
    calls: [],
    db: [],
    providerBodies: [],
    logs: [],
    credentialReads: 0,
    ...overrides.state,
  };
  const fetchImpl = async (input, init = {}) => {
    const url = new URL(String(input));
    const call = { url, init, body: init.body ? JSON.parse(init.body) : null };
    state.calls.push(call);
    if (url.hostname === "generativelanguage.googleapis.com") {
      state.providerBodies.push(call.body);
      if (overrides.provider) return overrides.provider(call, state);
      return ok({
        candidates: [
          {
            content: {
              parts: [{ functionCall: { name: "write_session_card", args: state.modelArgs } }],
            },
          },
        ],
      });
    }
    state.db.push({ method: init.method ?? "GET", path: url.pathname, query: url.search });
    const path = url.pathname;
    if (overrides[path]) return overrides[path](call, state);
    if (path === "/rest/v1/notebooks") return ok(state.notebook ? [state.notebook] : []);
    // The card's input is redacted for removed and forgotten names (as the
    // brief's is), fail-closed.
    if (path === "/rest/v1/rpc/redact_suppressed_text" && init.method === "POST") {
      state.redactions = [...(state.redactions ?? []), call.body.p_text];
      return ok((state.suppressed ?? []).reduce((t, n) => t.replaceAll(n, "someone"), call.body.p_text));
    }
    throw new Error(`unexpected database request ${init.method ?? "GET"} ${url}`);
  };
  const handle = createCloseSessionHandler({
    supabaseUrl: "https://example.supabase.co",
    publishableKey: "public-test-key",
    getPermanentCredential: async () => {
      state.credentialReads += 1;
      return "permanent-test-key";
    },
    fetchImpl,
    now: () => clock,
    sleep: async () => {},
    log: (fields) => state.logs.push(JSON.stringify(fields)),
    ...overrides.deps,
  });
  return { state, handle };
}

const parse = (response) => JSON.parse(response.body);

// ── authentication and visibility ────────────────────────────────────────

test("401 without the authorizer's user or a bearer token", async () => {
  const { state, handle } = world();
  const noUser = await handle(requestEvent(v3Body(), { requestContext: {} }));
  const noBearer = await handle(requestEvent(v3Body(), { headers: {} }));
  assert.equal(noUser.statusCode, 401);
  assert.equal(noBearer.statusCode, 401);
  assert.equal(state.calls.length, 0);
});

test("400 for a malformed notebook id", async () => {
  const { state, handle } = world();
  const response = await handle(requestEvent(v3Body(), { pathParameters: { notebookId: "nope" } }));
  assert.equal(response.statusCode, 400);
  assert.equal(state.calls.length, 0);
});

test("404 when RLS hides the notebook", async () => {
  const { state, handle } = world({ state: { notebook: null } });
  const response = await handle(requestEvent());
  assert.equal(response.statusCode, 404);
  assert.equal(state.providerBodies.length, 0);
});

test("the database requests are the notebook read and the redaction, made as the user", async () => {
  const { state, handle } = world();
  await handle(requestEvent());
  const db = state.calls.filter((call) => call.url.hostname === "example.supabase.co");
  assert.deepEqual(db.map((call) => call.url.pathname), [
    "/rest/v1/notebooks",
    "/rest/v1/rpc/redact_suppressed_text",
  ]);
  for (const call of db) {
    assert.equal(call.init.headers.authorization, "Bearer signed-user-token");
    assert.equal(call.init.headers.apikey, "public-test-key");
    assert.equal(JSON.stringify(call.init.headers).includes("service"), false);
  }
});

test("a REST 401 means the user's token is no longer valid", async () => {
  const { handle } = world({ "/rest/v1/notebooks": () => status(401) });
  const response = await handle(requestEvent());
  assert.equal(response.statusCode, 401);
});

// ── LM-93: the Lambda writes nothing and reads no text ───────────────────

test("a close writes nothing to the database and calls no save or snapshot function", async () => {
  const { state, handle } = world();
  const response = await handle(requestEvent());
  assert.equal(response.statusCode, 200);
  assert.deepEqual(
    state.db.map((entry) => `${entry.method} ${entry.path}`),
    ["GET /rest/v1/notebooks", "POST /rest/v1/rpc/redact_suppressed_text"],
    "only the notebook read and the read-only redaction",
  );
  const selected = new URLSearchParams(state.db[0].query).get("select").split(",");
  assert.deepEqual(selected.sort(), ["conversation_mode", "id", "revision", "transcript_forgotten_at"]);
});

test("a draft close writes nothing either", async () => {
  const { state, handle } = world();
  const response = await handle(requestEvent(v3Body({ draft: true })));
  assert.equal(response.statusCode, 200);
  assert.deepEqual(
    state.db.map((entry) => `${entry.method} ${entry.path}`),
    ["GET /rest/v1/notebooks", "POST /rest/v1/rpc/redact_suppressed_text"],
  );
});

// ── PR #60 for the card: removed and forgotten names never reach the model ──

test("the turns and candidate names go through one redact_suppressed_text call", async () => {
  const { state, handle } = world();
  await handle(requestEvent());
  assert.equal(state.redactions.length, 1);
  const sent = state.redactions[0];
  assert.ok(sent.includes(appTurns.find((t) => t.speaker === "user").text));
  for (const item of appCandidates) assert.ok(sent.includes(item.name));
});

test("a suppressed name is redacted from the transcript and its candidate is not offered", async () => {
  const { state, handle } = world({ state: { suppressed: ["Project Atlas"] } });
  const response = await handle(requestEvent());
  assert.equal(response.statusCode, 200);
  const message = JSON.stringify(state.providerBodies[0].contents);
  assert.equal(message.includes("Project Atlas"), false, "a suppressed name reached the model");
  assert.ok(message.includes("Anika"), "an unrelated name still appears");
  const remembered = parse(response).card.remember.map((item) => item.name);
  assert.equal(remembered.includes("Project Atlas"), false);
  assert.equal(remembered.includes("someone"), false);
});

test("if the card's redaction fails, or answers malformed, the model is never called", async () => {
  for (const answer of [() => status(500), () => ok({ not: "text" }), () => ok("one part only")]) {
    const { state, handle } = world({ "/rest/v1/rpc/redact_suppressed_text": answer });
    const response = await handle(requestEvent());
    assert.equal(response.statusCode, 503);
    assert.equal(state.providerBodies.length, 0);
  }
});

test("the database client has no way to write", async () => {
  const seen = [];
  const db = supabaseClient({
    supabaseUrl: "https://example.supabase.co",
    publishableKey: "k",
    authorization: "Bearer t",
    fetchImpl: async (url, init) => {
      seen.push(`${init.method} ${new URL(String(url)).pathname}`);
      return ok("x");
    },
  });
  // select, plus rpc limited to the read-only (STABLE) redact_suppressed_text
  // the card and the brief run over the app's text (PR #60).
  assert.deepEqual(Object.keys(db), ["select", "rpc"]);
  await db.select("notebooks", { id: "eq.1" });
  await db.rpc("redact_suppressed_text", { p_text: "x" });
  for (const name of ["save_session_brief", "save_session_card", "commit_notebook", "forget_entity", "redact_forgotten_text"]) {
    assert.throws(() => db.rpc(name, {}), /not allowed/);
  }
  assert.deepEqual(seen, ["GET /rest/v1/notebooks", "POST /rest/v1/rpc/redact_suppressed_text"]);
});

test("the turns come from the request body: the transcript is never read from the database", async () => {
  const { state, handle } = world();
  await handle(requestEvent());
  assert.equal(state.db.some((entry) => entry.path.includes("conversation_turns")), false);
  const message = state.providerBodies[0].contents[0].parts[0].text;
  assert.match(message, /Anika is moving to Brooklyn next month/);
  assert.doesNotMatch(message, /Maya/);
});

test("the card text goes back in the response, not into the database", async () => {
  const { state, handle } = world();
  const response = await handle(requestEvent());
  const { status: outcome, card } = parse(response);
  assert.equal(outcome, "ready");
  assert.equal(card.title, "Maya's move and a slower week", "quotes and the period stripped");
  assert.equal(state.db.every((entry) => entry.method === "GET" || entry.path === "/rest/v1/rpc/redact_suppressed_text"), true);
});

test("a close in the old shapes (no version, version 2) is refused: they read the database and saved plaintext", async () => {
  for (const body of [null, {}, { draft: true }, { ...v3Body(), version: 2 }, { ...v3Body(), version: 1 }]) {
    const { state, handle } = world();
    const response = await handle(requestEvent(body));
    assert.equal(response.statusCode, 400, JSON.stringify(body));
    assert.deepEqual(parse(response), { status: "rejected", code: "invalidRequest" });
    assert.equal(state.calls.length, 0);
  }
});

test("malformed v3 bodies are 400s before any call", async () => {
  const bad = [
    v3Body({ turns: [] }),
    v3Body({ turns: [{ speaker: "robot", text: "x" }] }),
    v3Body({ turns: [{ speaker: "user", text: "" }] }),
    v3Body({ turns: [{ speaker: "user", text: "x".repeat(25_001) }] }),
    v3Body({ candidates: [{ key: "not-a-hash", name: "A" }] }),
    v3Body({ candidates: [appCandidates[0], appCandidates[0]] }),
    v3Body({ sourceRevision: undefined }),
    v3Body({ sourceRevision: -1 }),
    v3Body({ sourceRevision: "7" }),
    v3Body({ draft: "yes" }),
  ];
  for (const body of bad) {
    const { state, handle } = world();
    const response = await handle(requestEvent(body));
    assert.equal(response.statusCode, 400, JSON.stringify(body).slice(0, 80));
    assert.equal(state.calls.length, 0);
  }
});

test("a base64-encoded body is read", async () => {
  const { handle } = world();
  const response = await handle(
    requestEvent(null, {
      body: Buffer.from(JSON.stringify(v3Body())).toString("base64"),
      isBase64Encoded: true,
    }),
  );
  assert.equal(response.statusCode, 200);
});

// ── the card ─────────────────────────────────────────────────────────────

test("a Just talk close returns a card that satisfies the contract", async () => {
  const { handle } = world();
  const response = await handle(requestEvent());
  assert.equal(response.statusCode, 200);
  const { card } = parse(response);
  assert.deepEqual(validate(schema, card), []);
  assert.equal(card.conversationMode, "just_talk");
  assert.equal(card.notebookId, notebookId);
  assert.equal(card.sourceRevision, 7);
  assert.equal(card.generatedAt, "2026-10-23T21:05:00.000Z");
  assert.equal(card.notes.length, 3);
});

test("the remember list is named by the app's key and carries the app's stand-in names", async () => {
  const { handle } = world();
  const { card } = parse(await handle(requestEvent()));
  assert.deepEqual(
    card.remember.map((item) => [item.entityId, item.name, item.type, item.isNew]),
    [
      [keyOf("maya"), "Anika", "person", false],
      [keyOf("project_atlas"), "Project Atlas", "project", false],
      [keyOf("running"), "running", "activity", true],
    ],
  );
  assert.equal(card.remember[0].note, "Moving to Brooklyn next month; you're helping her pack.");
});

test("the model is asked once, with the function forced, no randomness and aliases for the entities", async () => {
  const { state, handle } = world();
  await handle(requestEvent());
  assert.equal(state.providerBodies.length, 1);
  const [body] = state.providerBodies;
  const geminiCall = state.calls.find(
    (call) => call.url.hostname === "generativelanguage.googleapis.com",
  );
  assert.match(geminiCall.url.pathname, /gemini-2\.5-flash:generateContent$/);
  assert.equal(geminiCall.init.headers["x-goog-api-key"], "permanent-test-key");
  assert.equal(body.generationConfig.temperature, 0);
  assert.deepEqual(body.tool_config.function_calling_config.allowed_function_names, [
    "write_session_card",
  ]);
  assert.deepEqual(
    body.tools[0].function_declarations[0].parameters.properties.entityNotes.items.properties
      .entityId.enum,
    ["e1", "e2", "e3"],
  );
  const message = body.contents[0].parts[0].text;
  assert.match(message, /\[e1\] Anika \(person\)/);
  assert.equal(message.includes(keyOf("maya")), false, "the entity key never goes to the model");
  assert.equal(body.system_instruction.parts[0].text, justTalkPrompt, "prompt unchanged");
});

test("at most 8 candidates are offered, in the app's order", async () => {
  const many = Array.from({ length: 12 }, (_, index) => ({
    key: keyOf(`e${index}`),
    name: `Name ${index}`,
    type: "person",
    isNew: false,
  }));
  const { state, handle } = world();
  await handle(requestEvent(v3Body({ candidates: many })));
  const message = state.providerBodies[0].contents[0].parts[0].text;
  assert.match(message, /\[e8\] Name 7/);
  assert.doesNotMatch(message, /\[e9\]/);
  const { card } = parse(await handle(requestEvent(v3Body({ candidates: many }))));
  assert.equal(card.remember.length, 8);
});

test("an unknown candidate type is other; notes for unknown ids are dropped", async () => {
  const { handle } = world({
    state: {
      modelArgs: {
        ...clone(modelArgs),
        entityNotes: [
          { entityId: "e1", note: "x".repeat(300) },
          { entityId: "zz", note: "invented" },
        ],
      },
    },
  });
  const candidates = [{ ...appCandidates[0], type: "wizard" }];
  const { card } = parse(await handle(requestEvent(v3Body({ candidates }))));
  assert.equal(card.remember.length, 1);
  assert.equal(card.remember[0].type, "other");
  assert.ok([...card.remember[0].note].length <= limits.entityNote);
  assert.equal(JSON.stringify(card).includes("invented"), false);
});

test("the card's revision is the lower of the notebook's and the app's", async () => {
  const behind = world();
  assert.equal(parse(await behind.handle(requestEvent(v3Body({ sourceRevision: 5 })))).card.sourceRevision, 5);
  const ahead = world();
  assert.equal(parse(await ahead.handle(requestEvent(v3Body({ sourceRevision: 99 })))).card.sourceRevision, 7);
});

test("a missing function call, title or notes is an invalid provider response", async () => {
  const noCall = world({ provider: () => ok({ candidates: [{ content: { parts: [{ text: "hi" }] } }] }) });
  assert.equal((await noCall.handle(requestEvent())).statusCode, 502);
  const noTitle = world({ state: { modelArgs: { ...clone(modelArgs), title: " " } } });
  const response = await noTitle.handle(requestEvent());
  assert.equal(response.statusCode, 502);
  assert.deepEqual(parse(response), { status: "rejected", code: "invalidProviderResponse" });
});

test("no user turns means no card and no model call", async () => {
  const { state, handle } = world();
  const turns = [
    { speaker: "assistant", text: "Hi, what's on your mind?" },
    { speaker: "user", text: "[omitted]" },
  ];
  const response = await handle(requestEvent(v3Body({ turns })));
  assert.equal(response.statusCode, 422);
  assert.deepEqual(parse(response), { status: "rejected", code: "nothingToSummarize" });
  assert.equal(state.providerBodies.length, 0);
});

test("other modes are 501 until LM-36", async () => {
  for (const mode of ["weekly_debrief", "session_prep", "first_session", "what_landed"]) {
    const { state, handle } = world({ state: { notebook: { ...fixture.notebook, conversation_mode: mode } } });
    const response = await handle(requestEvent());
    assert.equal(response.statusCode, 501, mode);
    assert.equal(state.providerBodies.length, 0);
  }
});

test("a notebook auto-forget has trimmed gets no card: 'unchanged', no model call", async () => {
  const { state, handle } = world({
    state: { notebook: { ...fixture.notebook, transcript_forgotten_at: "2026-10-23T22:00:00Z" } },
  });
  for (const draft of [false, true]) {
    const response = await handle(requestEvent(v3Body({ draft })));
    assert.equal(response.statusCode, 200);
    assert.deepEqual(parse(response), { status: "unchanged" });
  }
  assert.equal(state.providerBodies.length, 0);
  assert.equal(state.credentialReads, 0);
});

test("a long transcript keeps only its last ~24,000 characters", async () => {
  const turns = Array.from({ length: 60 }, (_, index) => ({
    speaker: index % 2 === 0 ? "user" : "assistant",
    text: `turn ${index} ${"x".repeat(1000)}`,
  }));
  const { state, handle } = world();
  await handle(requestEvent(v3Body({ turns })));
  const message = state.providerBodies[0].contents[0].parts[0].text;
  assert.match(message, /The start of a long conversation was left out/);
  assert.match(message, /turn 59 /);
  assert.doesNotMatch(message, /turn 0 /);
  const transcript = message.slice(message.search(/^(You|Lumen):/m));
  assert.ok(transcript.length <= limits.transcriptChars);
});

// ── provider failures ────────────────────────────────────────────────────

test("429s are retried, then reported as rateLimited", async () => {
  let attempts = 0;
  const { handle } = world({
    provider: () => {
      attempts += 1;
      return status(429);
    },
  });
  const response = await handle(requestEvent());
  assert.equal(response.statusCode, 429);
  assert.deepEqual(parse(response), { status: "rejected", code: "rateLimited" });
  assert.equal(attempts, 3);
});

test("a 429 followed by success still produces the card", async () => {
  let attempts = 0;
  const { handle } = world({
    provider: (call, current) => {
      attempts += 1;
      if (attempts === 1) return status(429);
      return ok({
        candidates: [
          {
            content: {
              parts: [{ functionCall: { name: "write_session_card", args: current.modelArgs } }],
            },
          },
        ],
      });
    },
  });
  assert.equal((await handle(requestEvent())).statusCode, 200);
  assert.equal(attempts, 2);
});

test("provider errors and a missing credential are providerUnavailable", async () => {
  const failing = world({ provider: () => status(500) });
  const failed = await failing.handle(requestEvent());
  assert.equal(failed.statusCode, 503);
  assert.equal(parse(failed).code, "providerUnavailable");

  const noKey = world({ deps: { getPermanentCredential: async () => "  " } });
  assert.equal((await noKey.handle(requestEvent())).statusCode, 503);

  const throwing = world({
    provider: () => {
      throw new Error("socket hang up");
    },
  });
  assert.equal((await throwing.handle(requestEvent())).statusCode, 503);
});

test("no model call starts once too little of the 30 s budget is left", async () => {
  let time = clock;
  const { state, handle } = world({
    deps: { now: () => time },
    "/rest/v1/notebooks": (call, current) => {
      time += 20_000; // a very slow Supabase read
      return ok([current.notebook]);
    },
  });
  const response = await handle(requestEvent());
  assert.equal(response.statusCode, 503);
  assert.equal(state.providerBodies.length, 0);
});

// ── logging ──────────────────────────────────────────────────────────────

test("logs carry ids, counts and latency, never what was said or written", async () => {
  const forbidden = [
    "Anika",
    "Brooklyn",
    "Atlas",
    "Sunday runs",
    "slower week",
    "pipeline",
    "signed-user-token",
    "permanent-test-key",
    keyOf("maya"),
  ];
  const { state, handle } = world();
  await handle(requestEvent());
  await handle(requestEvent(v3Body({ draft: true })));
  assert.ok(state.logs.length >= 2);
  for (const line of state.logs) {
    for (const text of forbidden) assert.equal(line.includes(text), false, `${text} in ${line}`);
  }
  const fields = JSON.parse(state.logs[0]);
  assert.equal(fields.event, "close");
  assert.equal(fields.notebookId, notebookId);
  assert.equal(fields.userId, "user-123");
  assert.equal(fields.statusCode, 200);
  assert.equal(fields.version, 3);
  assert.equal(fields.candidates, 3);
  assert.equal(JSON.parse(state.logs[1]).draft, true);
});

// ── validation helpers ───────────────────────────────────────────────────

test("validateQuotes keeps verbatim user substrings and drops everything else", () => {
  const userTurns = [
    { speaker: "user", text: "I found out from Priya, not from my own manager. It stung." },
    { speaker: "user", text: "I was up at three again the night before the demo." },
  ];
  const card = {
    title: "Prep",
    quotes: [
      { entryId: "a", day: "2026-10-21", text: "I found out from Priya, not from my own manager." },
      { entryId: "b", day: "2026-10-21", text: "I found out from Priya, not my manager." },
    ],
    topics: [
      {
        rank: 1,
        title: "Reorg",
        quotes: [
          { entryId: "c", day: "2026-10-21", text: "  It stung.  " },
          { entryId: "d", day: "2026-10-21", text: "That's a big move." },
          { entryId: "e", day: "2026-10-21", text: "" },
          { entryId: "f", day: "2026-10-21" },
        ],
      },
      {
        rank: 2,
        title: "Sleep",
        quotes: [{ entryId: "g", day: "2026-10-22", text: "up at three again" }],
      },
      { rank: 3, title: "Lead role" },
    ],
  };
  const checked = validateQuotes(card, userTurns);
  assert.deepEqual(
    checked.quotes.map((quote) => quote.entryId),
    ["a"],
  );
  assert.deepEqual(checked.topics[0].quotes, [
    { entryId: "c", day: "2026-10-21", text: "It stung." },
  ]);
  assert.deepEqual(
    checked.topics[1].quotes.map((quote) => quote.entryId),
    ["g"],
  );
  assert.deepEqual(checked.topics[2], { rank: 3, title: "Lead role" });
  assert.equal(card.quotes.length, 2, "the input card is not changed");

  assert.deepEqual(
    validateQuotes({ topics: [{ quotes: [{ text: "x" }] }] }, []).topics[0].quotes,
    [],
  );
  const justTalk = { notes: ["a"] };
  assert.deepEqual(validateQuotes(justTalk, userTurns), justTalk);
});

test("Lumen's lines never count as the user's words", () => {
  const checked = validateQuotes(
    { quotes: [{ entryId: "a", day: "2026-10-21", text: "That's a big move." }] },
    fixture.turns.filter((turn) => turn.speaker === "user"),
  );
  assert.deepEqual(checked.quotes, []);
});

test("cleanText collapses, unquotes and clamps", () => {
  assert.equal(cleanText("  “A  title”  ", 60), "A title");
  assert.equal(cleanText(42, 60), "");
  assert.equal(cleanText("abcdef", 4), "abc…");
  assert.equal([...cleanText("😀".repeat(10), 5)].length, 5);
});

test("justTalkFromModel ignores ids outside the candidates", () => {
  const fields = justTalkFromModel(
    { title: "T", summary: "S", notes: ["n"], entityNotes: [{ entityId: "zz", note: "x" }] },
    [{ entityId: "maya" }],
  );
  assert.equal(fields.entityNotes.size, 0);
});

test("buildTranscript keeps the end of a single over-long turn", () => {
  const { text, trimmed } = buildTranscript(
    [{ speaker: "user", text: `${"a".repeat(100)}END` }],
    50,
  );
  assert.ok(trimmed);
  assert.equal(text.length, 50);
  assert.ok(text.endsWith("END"));
});

test("the function declaration has no enum when there are no candidates", () => {
  const declaration = writeSessionCardFunction([]);
  assert.deepEqual(declaration.parameters.properties.entityNotes.items.properties.entityId, {
    type: "string",
  });
  assert.match(justTalkPrompt, /at most 60 characters/);
  assert.match(justTalkPrompt, /at most 280 characters/);
  assert.match(justTalkPrompt, /at most 80 characters/);
});

// ── Drafts: written while the conversation goes on ─────────────────────────

const draftEvent = () => requestEvent({ body: JSON.stringify({ draft: true }) });

