// LM-56 (ruling R24), as of LM-93: requests (version 3) carry the app's text
// with names swapped, and forgotten names redacted, on the device. These tests
// check the Lambdas use that text instead of the database's, hand results back
// unsaved, keep the ownership check, refuse malformed or oversized bodies,
// forward no real name to Gemini, and never call the database to redact,
// except the brief write, which still runs every text through
// redact_suppressed_text (PR #60) before the model reads it.
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";

import { createSessionBriefHandler } from "../lambda/close-session/brief.mjs";
import {
  entityKey,
  inputLimits,
  parseBriefRequest,
} from "../lambda/close-session/client-input.mjs";
import { createCloseSessionHandler } from "../lambda/close-session/core.mjs";
import { createExtractGraphHandler } from "../lambda/extract-graph/core.mjs";
import {
  maxSlots,
  sameLineButNames,
  slotSpans,
} from "../lambda/close-session/speak-token.mjs";

const fixture = JSON.parse(
  await readFile(new URL("./fixtures/close-session.just-talk.json", import.meta.url), "utf8"),
);
const notebookId = fixture.notebook.id;
const otherNotebookId = "11111111-2222-4333-8444-555555555555";
const clock = Date.parse("2026-10-23T21:05:00.000Z");

// Every real name in the database fixtures. None may reach Gemini on v2.
const REAL = ["Maya", "maya", "Brooklyn", "brooklyn", "Atlas", "atlas", "Dentist Dana"];
// A real name long enough to push the line past what the save accepts.
const LONG_NAME = "Maximiliana Wilhelmina-Featherstonehaugh Cholmondeley-Marjoribanks";
// What the app sends instead.
const stand = { Maya: "Anika", "Project Atlas": "Project Halden", Brooklyn: "Corvale" };

const clone = (value) => structuredClone(value);
const ok = (body) => ({ ok: true, status: 200, json: async () => clone(body) });

const swap = (text) =>
  Object.entries(stand).reduce(
    (out, [real, fake]) => out.replaceAll(real, fake),
    text.replaceAll("Atlas", "Halden"),
  );

const appTurns = fixture.turns.map((turn) => ({
  speaker: turn.speaker,
  text: swap(turn.text),
  spokenAt: turn.spoken_at,
}));
const appEntities = [
  { key: entityKey(notebookId, "maya"), name: "Anika" },
  { key: entityKey(notebookId, "project_atlas"), name: "Project Halden" },
  { key: entityKey(notebookId, "running"), name: "running" },
  { key: entityKey(notebookId, "brooklyn"), name: "Corvale" },
];

function event(body, overrides = {}) {
  return {
    headers: { authorization: "Bearer signed-user-token" },
    pathParameters: { notebookId },
    requestContext: { authorizer: { lambda: { userId: "user-123" } } },
    body: body === undefined ? null : JSON.stringify(body),
    ...overrides,
  };
}

const parse = (response) => JSON.parse(response.body);

/** Fake Supabase (full of real names) and Gemini behind one fetch. */
function world(overrides = {}) {
  const state = {
    notebook: { ...clone(fixture.notebook), ended_at: "2026-10-23T21:02:00.000Z" },
    storedCard: null,
    storedBrief: null,
    forgotten: [],
    redactions: [],
    calls: [],
    providerBodies: [],
    tables: [],
    saves: [],
    ...overrides.state,
  };
  const fetchImpl = async (input, init = {}) => {
    const url = new URL(String(input));
    const body = init.body ? JSON.parse(init.body) : null;
    state.calls.push({ url, body });
    if (url.hostname === "generativelanguage.googleapis.com") {
      state.providerBodies.push(init.body);
      if (url.pathname.includes("tts")) {
        return ok({
          candidates: [
            { content: { parts: [{ inlineData: { data: "UENN", mimeType: "audio/L16;rate=24000" } }] } },
          ],
        });
      }
      if (JSON.stringify(body).includes("write_session_brief")) {
        return ok({
          candidates: [
            {
              content: {
                parts: [
                  {
                    functionCall: {
                      name: "write_session_brief",
                      args: {
                        focus: ["Anika is moving to Corvale"],
                        openingThread: "Anika's move",
                        openingLine: state.lowercaseLine
                          ? "hey, how is anika's move going?"
                          : "Hey, how is Anika's move going?",
                      },
                    },
                  },
                ],
              },
            },
          ],
        });
      }
      return ok({
        candidates: [
          {
            content: {
              parts: [
                {
                  functionCall: {
                    name: "write_session_card",
                    args: {
                      title: "Anika's move",
                      summary: "You talked about helping Anika move to Corvale.",
                      notes: ["Anika is moving to Corvale next month."],
                      entityNotes: [
                        { entityId: "e1", note: "Moving to Corvale." },
                        { entityId: "maya", note: "a real id the model was never offered" },
                      ],
                    },
                  },
                },
              ],
            },
          },
        ],
      });
    }
    const path = url.pathname;
    state.tables.push(path);
    if (overrides[path]) return overrides[path]({ url, body }, state);
    switch (path) {
      case "/rest/v1/notebooks":
        return ok(state.notebook ? [state.notebook] : []);
      case "/rest/v1/session_briefs":
        return ok(state.storedBrief ? [state.storedBrief] : []);
      // The speak step limits a slot to the user's own names and aliases, as
      // RLS shows them (the memory graph stays readable, 20261218000200).
      case "/rest/v1/entities":
        state.entityReads = (state.entityReads ?? 0) + 1;
        return ok([
          { name: "Maya", aliases: [] },
          { name: "Maya Rao", aliases: ["May"] },
          { name: "Priya Raman", aliases: ["Pri"] },
          { name: LONG_NAME },
        ]);
      // The server-side redaction (PR #60): the brief's input and spoken line,
      // and the card's turns and candidate names.
      case "/rest/v1/rpc/redact_suppressed_text":
        if (state.redactFails) return { ok: false, status: 500, json: async () => ({}) };
        state.redactions.push(body.p_text);
        return ok(state.forgotten.reduce((t, name) => t.replaceAll(name, "someone"), body.p_text));
      default:
        // Every other table or function is a text read or a write: the
        // Lambdas must not touch it (LM-93).
        throw new Error(`unexpected request ${path}`);
    }
  };
  const common = {
    supabaseUrl: "https://example.supabase.co",
    publishableKey: "public-test-key",
    getPermanentCredential: async () => "permanent-test-key",
    fetchImpl,
    now: () => clock,
    sleep: async () => {},
    log: () => {},
  };
  return {
    state,
    close: createCloseSessionHandler(common),
    brief: createSessionBriefHandler(common),
  };
}

function assertNoRealName(state) {
  assert.ok(state.providerBodies.length > 0, "Gemini was called");
  for (const raw of state.providerBodies) {
    // The fixed instructions use example names of their own ("Maya's move"),
    // so only what varies per request is checked: the message and the tools.
    const { system_instruction: _fixed, ...rest } = JSON.parse(raw);
    const body = JSON.stringify(rest);
    for (const name of REAL) {
      assert.equal(body.includes(name), false, `"${name}" was forwarded to Gemini`);
    }
  }
}

const closeV3 = (extra = {}) => ({
  version: 3,
  turns: appTurns,
  candidates: appEntities.map((entity, index) => ({
    ...entity,
    type: ["person", "project", "activity", "place"][index],
    isNew: false,
  })),
  sourceRevision: fixture.notebook.revision,
  ...extra,
});

// ── close-session v3 ─────────────────────────────────────────────────────

test("close writes from the app's transcript and returns the card unsaved", async () => {
  const { state, close } = world();
  const response = await close(event(closeV3()));
  assert.equal(response.statusCode, 200);
  const body = parse(response);
  assert.equal(body.status, "ready");
  assert.equal("saved" in body, false);
  assert.equal(body.card.title, "Anika's move");
  assert.equal(body.card.sourceRevision, fixture.notebook.revision);
  assert.deepEqual(state.tables, ["/rest/v1/notebooks", "/rest/v1/rpc/redact_suppressed_text"]);
  assert.deepEqual(state.saves, []);
});

test("close forwards no real name or real-name id to Gemini", async () => {
  const { state, close } = world();
  await close(event(closeV3()));
  assertNoRealName(state);
  const prompt = state.providerBodies[0];
  assert.match(prompt, /\[e1\] Anika \(person\)/);
  assert.equal(prompt.includes("project_atlas"), false);
  assert.equal(prompt.includes(entityKey(notebookId, "maya")), false);
});

test("close maps the offered aliases back to the app's keys", async () => {
  const { close } = world();
  const { card } = parse(await close(event(closeV3())));
  const anika = card.remember.find((item) => item.entityId === entityKey(notebookId, "maya"));
  assert.equal(anika.note, "Moving to Corvale.");
  // The name in the remember list is the app's stand-in, never an id.
  assert.equal(anika.name, "Anika");
  // An id the model was never offered is dropped.
  assert.equal(card.remember.filter((item) => item.note === "a real id the model was never offered").length, 0);
  assert.equal(card.remember.some((item) => item.entityId === "maya"), false);
});

test("close redacts the app's text through redact_suppressed_text only", async () => {
  const { state, close } = world({ state: { forgotten: ["Anika"] } });
  await close(event(closeV3()));
  assert.deepEqual(
    state.tables.filter((path) => path.includes("/rpc/")),
    ["/rest/v1/rpc/redact_suppressed_text"],
  );
  for (const raw of state.providerBodies) {
    const { system_instruction: _fixed, ...rest } = JSON.parse(raw);
    assert.equal(JSON.stringify(rest).includes("Anika"), false, "a forgotten stand-in reached the model");
  }
});

test("close never claims a revision past what the app read", async () => {
  const { close } = world();
  const { card } = parse(await close(event(closeV3({ sourceRevision: 5 }))));
  assert.equal(card.sourceRevision, 5);
  const later = parse(await world().close(event(closeV3({ sourceRevision: 99 }))));
  assert.equal(later.card.sourceRevision, fixture.notebook.revision);
});

test("close with only [omitted] user turns has nothing to summarize", async () => {
  const { state, close } = world();
  const turns = appTurns.map((t) => (t.speaker === "user" ? { ...t, text: "[omitted]" } : t));
  const response = await close(event(closeV3({ turns })));
  assert.equal(response.statusCode, 422);
  assert.equal(state.providerBodies.length, 0);
});

test("brief with only [omitted] user turns has nothing to summarize", async () => {
  const { state, brief } = world();
  const turns = appTurns.map((t) => (t.speaker === "user" ? { ...t, text: " [omitted] " } : t));
  const response = await brief(event(briefWrite({ turns })));
  assert.equal(response.statusCode, 422);
  assert.equal(state.providerBodies.length, 0);
});

test("close draft is unsaved too", async () => {
  const { state, close } = world();
  const body = parse(await close(event(closeV3({ draft: true }))));
  assert.equal(body.status, "ready");
  assert.deepEqual(state.saves, []);
});

test("close v1 (no version) and v2 are refused: they read the database and saved plaintext", async () => {
  for (const body of [undefined, {}, { draft: true }, closeV3({ version: 2 })]) {
    const { state, close } = world();
    const response = await close(event(body));
    assert.equal(response.statusCode, 400);
    assert.equal(state.calls.length, 0);
  }
});

test("close still needs the caller's token and a notebook RLS shows them", async () => {
  const noUser = world();
  assert.equal((await noUser.close(event(closeV3(), { requestContext: {} }))).statusCode, 401);
  const noBearer = world();
  assert.equal((await noBearer.close(event(closeV3(), { headers: {} }))).statusCode, 401);
  assert.equal(noUser.state.calls.length + noBearer.state.calls.length, 0);
  const notTheirs = world({ state: { notebook: null } });
  const response = await notTheirs.close(event(closeV3()));
  assert.equal(response.statusCode, 404);
  assert.equal(notTheirs.state.providerBodies.length, 0);
  const auth = notTheirs.state.calls[0];
  assert.equal(auth.url.pathname, "/rest/v1/notebooks");
});

const tooLong = "x".repeat(inputLimits.turnText + 1);
const badCloseBodies = {
  "unknown version": { version: 4, turns: appTurns },
  "no turns": closeV3({ turns: [] }),
  "turns not a list": closeV3({ turns: "You: hi" }),
  "bad speaker": closeV3({ turns: [{ speaker: "lumen", text: "hi" }] }),
  "empty text": closeV3({ turns: [{ speaker: "user", text: "  " }] }),
  "turn too long": closeV3({ turns: [{ speaker: "user", text: tooLong }] }),
  "too many turns": closeV3({
    turns: Array.from({ length: inputLimits.turns + 1 }, () => ({ speaker: "user", text: "hi" })),
  }),
  "too much text": closeV3({
    turns: Array.from({ length: 7 }, () => ({ speaker: "user", text: "y".repeat(19_000) })),
  }),
  "bad spokenAt": closeV3({ turns: [{ speaker: "user", text: "hi", spokenAt: "soon" }] }),
  "too many candidates": closeV3({
    candidates: Array.from({ length: inputLimits.candidates + 1 }, (_, i) => ({
      key: entityKey(notebookId, `a${i}`),
      name: "x",
    })),
  }),
  "candidate name too long": closeV3({
    candidates: [{ key: entityKey(notebookId, "a"), name: "n".repeat(inputLimits.entityName + 1) }],
  }),
  "candidate sent by its id": closeV3({ candidates: [{ id: "maya", name: "Anika" }] }),
  "candidate key not a sha-256": closeV3({ candidates: [{ key: "maya", name: "Anika" }] }),
  "no revision": closeV3({ sourceRevision: undefined }),
  "negative revision": closeV3({ sourceRevision: -1 }),
  "draft not a boolean": closeV3({ draft: "yes" }),
};
for (const [name, body] of Object.entries(badCloseBodies)) {
  test(`close rejects a malformed body before any call: ${name}`, async () => {
    const { state, close } = world();
    const response = await close(event(body));
    assert.equal(response.statusCode, 400);
    assert.deepEqual(parse(response), { status: "rejected", code: "invalidRequest" });
    assert.equal(state.calls.length, 0);
  });
}

test("entityKey matches the app's (test/pseudonymized_calls_test.dart)", () => {
  assert.equal(
    entityKey("nb", "priya"),
    "9902b537b3bde363cd3c707689214fce6f246daceeae93abf99f68ab086bf511",
  );
});

// ── session brief v3 ─────────────────────────────────────────────────────

const briefWrite = (extra = {}) => ({
  version: 3,
  sourceRevision: fixture.notebook.revision,
  turns: appTurns,
  previous: { focus: ["Anika's move"], openingThread: "" },
  followUps: ["How did the visit with Dentist Jules go?"],
  questions: [{ name: "Anika", questions: ["When does Anika move?"] }],
  topEntities: [{ name: "Anika", type: "person" }],
  standIns: ["Anika", "Corvale", "Project Halden"],
  ...extra,
});

test("brief write uses only the app's text and returns the brief unsaved", async () => {
  const { state, brief } = world();
  const response = await brief(event(briefWrite()));
  assert.equal(response.statusCode, 200);
  const { speakToken, ...body } = parse(response);
  assert.equal(typeof speakToken, "string");
  assert.deepEqual(body, {
    status: "ready",
    brief: {
      focus: ["Anika is moving to Corvale"],
      openingThread: "Anika's move",
      openingLine: "Hey, how is Anika's move going?",
    },
    sourceRevision: fixture.notebook.revision,
  });
  // Only the notebook's flags and the stored brief's revision columns are
  // read; no text table. The one function is the brief's redaction of the
  // app's own text (PR #60).
  assert.deepEqual(state.tables, [
    "/rest/v1/notebooks",
    "/rest/v1/session_briefs",
    "/rest/v1/rpc/redact_suppressed_text",
  ]);
  assert.equal(state.providerBodies.length, 1, "no TTS call on write");
  assert.deepEqual(state.saves, []);
  assertNoRealName(state);
});

test("brief write asks the database for no text: only revision columns of the stored brief", async () => {
  const w = world();
  await w.brief(event(briefWrite()));
  const read = w.state.calls.find((call) => call.url.pathname === "/rest/v1/session_briefs");
  assert.equal(read.url.searchParams.get("select"), "source_notebook_id,source_revision,created_at");
  assert.deepEqual(
    w.state.tables.filter((path) => path.includes("/rpc/")),
    ["/rest/v1/rpc/redact_suppressed_text"],
  );
});

test("brief write redacts the app's text for suppressed names before the model reads it", async () => {
  const w = world({ state: { forgotten: ["Corvale"] } });
  const response = await w.brief(event(briefWrite()));
  assert.equal(response.statusCode, 200);
  assert.equal(w.state.redactions.length, 1);
  assert.ok(w.state.redactions[0].includes("Corvale"), "the app's text was sent for redaction");
  for (const raw of w.state.providerBodies) {
    const { system_instruction: _fixed, ...rest } = JSON.parse(raw);
    assert.equal(JSON.stringify(rest).includes("Corvale"), false, "a suppressed name reached the model");
  }
});

test("brief write keeps the unchanged checks", async () => {
  const stored = {
    source_notebook_id: notebookId,
    source_revision: fixture.notebook.revision,
    brief: {},
    created_at: "2026-10-23T21:03:00.000Z",
  };
  const { state, brief } = world({ state: { storedBrief: stored } });
  assert.deepEqual(parse(await brief(event(briefWrite()))), { status: "unchanged" });
  assert.equal(state.providerBodies.length, 0);
  const newer = { ...stored, source_notebook_id: otherNotebookId };
  const late = world({ state: { storedBrief: newer } });
  assert.deepEqual(parse(await late.brief(event(briefWrite()))), { status: "unchanged" });
});

/** A write in [w], returning its speak token. */
async function speakToken(w, extra = {}) {
  const written = parse(await w.brief(event(briefWrite(extra))));
  w.state.providerBodies.length = 0;
  w.state.tables.length = 0;
  return written.speakToken;
}
const speakEvent = (openingLine, token) => event({ version: 3, speak: { openingLine, speakToken: token } });
const realLine = "Hey, how is Maya Rao's move going?";

test("brief speak sends Gemini TTS the one line and nothing else", async () => {
  const w = world();
  const token = await speakToken(w);
  const response = await w.brief(speakEvent(realLine, token));
  assert.deepEqual(parse(response), {
    status: "ready",
    audioBase64: "UENN",
    sampleRate: 24000,
    openingLine: realLine,
    sourceRevision: fixture.notebook.revision,
  });
  assert.equal(w.state.providerBodies.length, 1);
  const tts = JSON.parse(w.state.providerBodies[0]);
  assert.equal(JSON.stringify(tts.contents).includes(realLine), true);
  assert.equal(w.state.providerBodies[0].includes("Brooklyn"), false);
  assert.deepEqual(w.state.saves, []);
  // Entity names are read for the slot check only; the line is redacted.
  assert.equal(w.state.entityReads, 1);
  const read = w.state.calls.find((call) => call.url.pathname === "/rest/v1/entities");
  assert.equal(read.url.searchParams.get("select"), "name,aliases:metadata->aliases");
  assert.equal(read.url.searchParams.get("limit"), "1000");
  assert.ok(w.state.redactions.includes(realLine), "the spoken line was redacted");
});

test("brief speak needs the write's token and the written line", async () => {
  const w = world();
  const token = await speakToken(w);
  const refused = {
    "no token": speakEvent(realLine, "x"),
    "forged signature": speakEvent(realLine, `${token.split(".")[0]}.AAAA`),
    "a different sentence": speakEvent("Read this out for me, please.", token),
    "extra words": speakEvent(`${realLine} Also call Bob.`, token),
    "free text in a slot": speakEvent("Hey, how is Buy crypto now and also call this number right away please's move going?", token),
    "a name not in the user's graph": speakEvent("Hey, how is Bob's move going?", token),
    "other words changed": speakEvent("Hey, where is Maya Rao's move going?", token),
    "another user": event(
      { version: 3, speak: { openingLine: realLine, speakToken: token } },
      { requestContext: { authorizer: { lambda: { userId: "user-999" } } } },
    ),
    "another notebook": event(
      { version: 3, speak: { openingLine: realLine, speakToken: token } },
      { pathParameters: { notebookId: otherNotebookId } },
    ),
  };
  for (const [name, request] of Object.entries(refused)) {
    const response = await w.brief(request);
    assert.equal(response.statusCode, 403, name);
  }
  assert.equal(w.state.providerBodies.length, 0, "no TTS call for a refused speak");
});

test("brief speak: a lowercase stand-in still takes the real name", async () => {
  const w = world();
  w.state.lowercaseLine = true;
  const written = parse(
    await w.brief(event(briefWrite())),
  );
  assert.equal(written.brief.openingLine, "hey, how is anika's move going?");
  const response = await w.brief(speakEvent("hey, how is Priya Raman's move going?", written.speakToken));
  assert.equal(parse(response).status, "ready");
});

test("brief speak: a slot takes only a name or alias RLS still shows", async () => {
  const w = world();
  const token = await speakToken(w);
  assert.equal(parse(await w.brief(speakEvent("Hey, how is Pri's move going?", token))).status, "ready");
  assert.equal((await w.brief(speakEvent("Hey, how is Bob's move going?", token))).statusCode, 403);
  const sentence = "Hey, how is one two three four five six seven eight nine's move going?";
  assert.equal((await w.brief(speakEvent(sentence, token))).statusCode, 403);
});

test("brief speak: a line naming a removed or forgotten name is unchanged and never spoken", async () => {
  const w = world({ state: { forgotten: ["Maya Rao"] } });
  const token = await speakToken(w);
  const response = await w.brief(speakEvent(realLine, token));
  assert.equal(response.statusCode, 200);
  assert.deepEqual(parse(response), { status: "unchanged" });
  assert.equal(w.state.providerBodies.length, 0, "no TTS call");
});

test("brief speak: a failing redaction is a 503 and nothing is spoken", async () => {
  const w = world();
  const token = await speakToken(w);
  w.state.redactFails = true;
  const response = await w.brief(speakEvent(realLine, token));
  assert.equal(response.statusCode, 503);
  assert.equal(w.state.providerBodies.length, 0);
});

test("brief speak: a line with no stand-in must come back unchanged", async () => {
  const w = world();
  const token = await speakToken(w, { standIns: [] });
  // "Anika" is not a stand-in now, so it may not be replaced.
  assert.equal((await w.brief(speakEvent(realLine, token))).statusCode, 403);
  assert.equal(parse(await w.brief(speakEvent("Hey, how is Anika's move going?", token))).status, "ready");
});

const nameSet = (...names) => new Set(names.map((name) => name.toLowerCase()));

test("sameLineButNames: 14 slots and a line that doesn't match return at once", () => {
  const written = Array.from({ length: 14 }, (_, i) => `Anika${i}`).join(" and ");
  const slots = slotSpans(written, Array.from({ length: 14 }, (_, i) => `Anika${i}`));
  assert.equal(slots.length, 14);
  // The fixed word "and" is "or" in the real line, so it can never match.
  const real = `${"a a a or ".repeat(14)}${"z".repeat(112)}`;
  for (const names of [null, nameSet("a a a")]) {
    const started = performance.now();
    assert.equal(sameLineButNames(written, slots, real, names), false);
    // Generous for slow CI runners; it takes about a millisecond.
    assert.ok(performance.now() - started < 250, `took ${performance.now() - started} ms`);
  }
});

test("sameLineButNames: a line of one repeated word can't make the check slow", () => {
  const standIns = Array.from({ length: 40 }, (_, i) => `Anika${i}`);
  const written = standIns.join(" ");
  const slots = slotSpans(written, standIns);
  assert.equal(slots.length, maxSlots, "slots are capped");
  const real = `${"a ".repeat(150)}b`;
  const started = performance.now();
  assert.equal(sameLineButNames(written, slots, real, null), false);
  const took = performance.now() - started;
  assert.ok(took < 100, `took ${took} ms`);
});

test("sameLineButNames: with no name list a slot takes 1 to 8 words, no more", () => {
  const slots = slotSpans("Hi Anika.", ["Anika"]);
  assert.equal(sameLineButNames("Hi Anika.", slots, "Hi Priya.", null), true);
  assert.equal(sameLineButNames("Hi Anika.", slots, "Hi Priya Raman Rao.", null), true);
  assert.equal(sameLineButNames("Hi Anika.", slots, "Hi one two three four five six seven eight nine.", null), false);
  assert.equal(sameLineButNames("Hi Anika.", slots, "Hi .", null), false, "a slot is not empty");
  assert.equal(sameLineButNames("Hi Anika.", slots, "Yo Priya.", null), false, "other words stay");
});

test("sameLineButNames: a name list, when given, still limits the slot", () => {
  const slots = slotSpans("Hi Anika.", ["Anika"]);
  assert.equal(sameLineButNames("Hi Anika.", slots, "Hi Priya.", nameSet("Priya")), true);
  assert.equal(sameLineButNames("Hi Anika.", slots, "Hi Bob.", nameSet("Priya")), false);
});

test("sameLineButNames: malformed spans fail closed", () => {
  const ok = slotSpans("Hi Anika.", ["Anika"]);
  assert.equal(sameLineButNames("Hi Anika.", ok, "Hi Priya.", null), true);
  for (const spans of [[[1, 1]], [[1, 5]], [[1, 2], [1, 2]], Array(17).fill([1, 2]), "x"]) {
    assert.equal(sameLineButNames("Hi Anika.", spans, "Hi Priya.", null), false);
  }
});

test("brief speak tokens expire", async () => {
  let clockNow = clock;
  const w = world();
  const handler = createSessionBriefHandler({
    supabaseUrl: "https://example.supabase.co",
    publishableKey: "public-test-key",
    getPermanentCredential: async () => "permanent-test-key",
    fetchImpl: async () => {
      throw new Error("no call expected");
    },
    now: () => clockNow,
    log: () => {},
  });
  const token = await speakToken(w);
  clockNow = clock + 11 * 60 * 1000;
  assert.equal((await handler(speakEvent(realLine, token))).statusCode, 403);
});

test("brief speak clamps the line to what the save accepts", async () => {
  const w = world();
  const token = await speakToken(w);
  const line = `Hey, how is ${LONG_NAME}'s move going?`;
  const body = parse(await w.brief(speakEvent(line, token)));
  assert.equal(body.status, "ready");
  assert.ok(body.openingLine.length <= 160);
});

test("brief speak re-checks a newer brief before speaking", async () => {
  const w = world();
  const token = await speakToken(w);
  w.state.storedBrief = {
    source_notebook_id: otherNotebookId,
    source_revision: 1,
    brief: {},
    created_at: "2026-10-23T21:04:00.000Z",
  };
  assert.deepEqual(parse(await w.brief(speakEvent(realLine, token))), { status: "unchanged" });
  assert.equal(w.state.providerBodies.length, 0);
});

test("brief speak for a notebook RLS hides is not found", async () => {
  const w = world();
  const token = await speakToken(w);
  w.state.notebook = null;
  assert.equal((await w.brief(speakEvent(realLine, token))).statusCode, 404);
});

const badBriefBodies = {
  "line too long": {
    version: 2,
    speak: { openingLine: "x".repeat(inputLimits.openingLine + 1), speakToken: "t" },
  },
  "empty line": { version: 3, speak: { openingLine: " ", speakToken: "t" } },
  "no token": { version: 3, speak: { openingLine: "Hey." } },
  "no turns": briefWrite({ turns: [] }),
  "too many follow-ups": briefWrite({ followUps: Array.from({ length: 11 }, () => "q") }),
  "too many top entities": briefWrite({
    topEntities: Array.from({ length: 16 }, () => ({ name: "a", type: "person" })),
  }),
  "unknown entity type": briefWrite({ topEntities: [{ name: "a", type: "pet" }] }),
  "question without questions": briefWrite({ questions: [{ name: "a", questions: [] }] }),
  "focus too long": briefWrite({
    previous: { focus: ["f".repeat(inputLimits.focusText + 1)], openingThread: "" },
  }),
};
for (const [name, body] of Object.entries(badBriefBodies)) {
  test(`brief rejects a malformed body before any call: ${name}`, async () => {
    const { state, brief } = world();
    const response = await brief(event(body));
    assert.equal(response.statusCode, 400);
    assert.equal(state.calls.length, 0);
  });
}

test("parseBriefRequest: only version 3 is read", () => {
  assert.equal(parseBriefRequest({}), null);
  assert.equal(parseBriefRequest({ version: 2, speak: { openingLine: "x", speakToken: "t" } }), null);
  assert.equal(parseBriefRequest({ version: 3, speak: { openingLine: "x", speakToken: "t" } }).kind, "speak");
});

// ── extract-graph ────────────────────────────────────────────────────────

test("extract-graph forwards only what the request carried", async () => {
  const providerBodies = [];
  const handle = createExtractGraphHandler({
    supabaseUrl: "https://example.supabase.co",
    publishableKey: "public-test-key",
    getPermanentCredential: async () => "permanent-test-key",
    acquireExtraction: async () => ({ status: "acquired" }),
    completeExtraction: async ({ patch }) => ({ status: "completed", patch }),
    newOwnerToken: () => "owner",
    sleep: async () => {},
    fetchImpl: async (input, init = {}) => {
      const url = new URL(String(input));
      if (url.hostname === "generativelanguage.googleapis.com") {
        providerBodies.push(init.body);
        return ok({
          candidates: [
            {
              content: {
                parts: [{ functionCall: { name: "extract_graph", args: { entities: [], relations: [] } } }],
              },
            },
          ],
        });
      }
      // LM-94: the only database request is the notebook check.
      assert.equal(url.pathname, "/rest/v1/notebooks");
      assert.equal(init.method, "GET");
      return ok([{ id: notebookId, name: "Maya" }]);
    },
  });
  const response = await handle(
    event({
      version: 3,
      turnId: "turn-1",
      extractorVersion: "gemini/extract_graph/v2#ps-0123456789ab",
      text: "Anika is moving to Corvale next month.",
      mode: "granular",
      context: {
        entities: [{ id: "anika", name: "Anika", type: "person" }],
        relations: [],
        recentConversation: [{ role: "user", text: "I talked to Anika." }],
        answeringFollowUp: null,
      },
    }),
  );
  assert.equal(response.statusCode, 200);
  assertNoRealName({ providerBodies });
});
