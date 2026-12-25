import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";

import { createExtractGraphHandler, withQuestions } from "../lambda/extract-graph/core.mjs";
import {
  entityDescriptionTargetLength,
  extractGraphFunction,
  granularPrompt,
  wikiPrompt,
} from "../lambda/extract-graph/prompts.mjs";

const notebookId = "8e03b8f4-4f20-4df3-8398-d854adc32b14";
const conversationFixture = JSON.parse(
  await readFile(
    new URL("../../contracts/fixtures/extract-graph-v1.conversation.json", import.meta.url),
    "utf8",
  ),
);

function requestEvent(overrides = {}) {
  return {
    headers: { authorization: "Bearer signed-user-token" },
    pathParameters: { notebookId },
    requestContext: { authorizer: { lambda: { userId: "user-123" } } },
    body: JSON.stringify({
      version: 3,
      turnId: "turn-123",
      extractorVersion: "gemini/extract_graph/v2",
      text: "Maya and I discussed Project Atlas.",
      mode: "granular",
      context: {
        entities: [
          { id: "maya", name: "Maya", type: "person" },
          { id: "project-atlas", name: "Project Atlas", type: "project" },
        ],
        relations: [],
        recentConversation: conversationFixture.recentConversation,
        answeringFollowUp: null,
      },
      ...overrides,
    }),
  };
}

// LM-94: the Lambda makes no redaction or fact-key call, so there is nothing
// to answer beyond the notebook check and Gemini.
const dependencies = (overrides = {}) => rawDependencies(overrides);

function rawDependencies(overrides = {}) {
  return {
    supabaseUrl: "https://example.supabase.co",
    publishableKey: "public-test-key",
    getPermanentCredential: async () => "permanent-test-key",
    acquireExtraction: async () => ({ status: "acquired" }),
    completeExtraction: async ({ patch }) => ({ status: "completed", patch }),
    newOwnerToken: () => "owner-test",
    now: () => 1_800_000_000_000,
    sleep: async () => {},
    fetchImpl: async (url) => {
      if (String(url).includes("/rest/v1/notebooks")) {
        return { ok: true, json: async () => [{ id: notebookId }] };
      }
      throw new Error("unexpected provider call");
    },
    ...overrides,
  };
}

function inMemoryExtractionStore() {
  let record = null;
  return {
    acquireExtraction: async ({ inputHash, ownerToken, leaseExpiresAt }) => {
      if (!record) {
        record = { status: "pending", inputHash, ownerToken, leaseExpiresAt };
        return { status: "acquired" };
      }
      if (record.inputHash !== inputHash) return { status: "mismatch" };
      if (record.status === "completed") {
        return { status: "completed", patch: record.patch };
      }
      return { status: "pending", retryAfterMs: 250 };
    },
    completeExtraction: async ({ inputHash, ownerToken, patch }) => {
      if (!record || record.inputHash !== inputHash) return { status: "mismatch" };
      if (record.status === "completed") {
        return { status: "completed", patch: record.patch };
      }
      if (record.ownerToken !== ownerToken) {
        return { status: "pending", retryAfterMs: 250 };
      }
      record = { ...record, status: "completed", patch };
      return { status: "completed", patch };
    },
  };
}

test("the full map comes first; introspective questions are listed after it", () => {
  assert.ok(granularPrompt.indexOf("QUESTIONS — last") > granularPrompt.indexOf("RELATIONS —"));
  assert.match(granularPrompt, /Return an EMPTY list when .* is about a death, a loss/);
  assert.match(granularPrompt, /never change which entities or relations you return/);
  assert.equal(Object.keys(extractGraphFunction.parameters.properties).at(-1), "questions");
});

test("a turn's questions land on the entities they are about; bad ones are dropped", () => {
  const entities = [{ name: "swimming", type: "activity" }, { name: "Priya", type: "person" }];
  assert.deepEqual(
    withQuestions(entities, [
      { entity: "Swimming ", question: " What does the water give you? " },
      { entity: "nobody", question: "Who?" },
    ]),
    [{ name: "swimming", type: "activity", questions: ["What does the water give you?"] }, entities[1]],
  );
  assert.deepEqual(withQuestions(entities, [null, { entity: "Priya", question: 3 }]), entities);
  assert.deepEqual(withQuestions(entities, [{ entity: "Priya", question: "x".repeat(201) }]), entities);
  assert.equal(withQuestions(entities, undefined), entities);
});

test("asks for descriptions below the server hard limit", () => {
  assert.equal(entityDescriptionTargetLength, 800);
  assert.match(wikiPrompt, /at most 800 characters/);
  assert.match(granularPrompt, /at most 800 characters/);
  assert.equal(
    extractGraphFunction.parameters.properties.entities.items.properties.description.maxLength,
    800,
  );
});

test("returns the canonical completed extraction without calling Gemini", async () => {
  const patch = {
    entities: [{ name: "Atlas", type: "project" }],
    relations: [],
    supersedes: [],
  };
  let credentialRead = false;
  let providerCalls = 0;
  const handle = createExtractGraphHandler(
    dependencies({
      acquireExtraction: async () => ({ status: "completed", patch }),
      getPermanentCredential: async () => {
        credentialRead = true;
        return "permanent-test-key";
      },
      fetchImpl: async (url) => {
        if (String(url).includes("/rest/v1/notebooks")) {
          return { ok: true, json: async () => [{ id: notebookId }] };
        }
        providerCalls += 1;
        throw new Error("Gemini must not be called for a completed extraction");
      },
    }),
  );

  const response = await handle(requestEvent());

  assert.equal(response.statusCode, 200);
  assert.deepEqual(JSON.parse(response.body), { patch });
  assert.equal(credentialRead, false);
  assert.equal(providerCalls, 0);
});

test("rejects unauthenticated extraction before reading secrets or calling providers", async () => {
  let touchedDependency = false;
  const handle = createExtractGraphHandler(
    dependencies({
      getPermanentCredential: async () => {
        touchedDependency = true;
        return "permanent-test-key";
      },
      fetchImpl: async () => {
        touchedDependency = true;
        throw new Error("should not be called");
      },
    }),
  );

  const event = requestEvent();
  event.requestContext = {};
  const response = await handle(event);

  assert.equal(response.statusCode, 401);
  assert.equal(touchedDependency, false);
});

test("returns a validated patch without returning the permanent credential", async () => {
  const requests = [];
  let cached;
  const handle = createExtractGraphHandler(
    dependencies({
      completeExtraction: async ({ id, patch }) => {
        cached = { key: id, patch };
        return { status: "completed", patch };
      },
      fetchImpl: async (url, options) => {
        requests.push({ url: String(url), options });
        if (requests.length === 1) {
          return { ok: true, json: async () => [{ id: notebookId }] };
        }
        return {
          ok: true,
          status: 200,
          json: async () => ({
            candidates: [
              {
                content: {
                  parts: [
                    {
                      functionCall: {
                        name: "extract_graph",
                        args: {
                          entities: [{ name: "Maya", type: "person" }],
                          relations: [],
                          supersedes: [],
                        },
                      },
                    },
                  ],
                },
              },
            ],
          }),
        };
      },
    }),
  );

  const response = await handle(requestEvent());
  const body = JSON.parse(response.body);

  assert.equal(response.statusCode, 200);
  assert.deepEqual(body.patch, {
    entities: [{ name: "Maya", type: "person" }],
    relations: [],
    supersedes: [],
  });
  assert.equal(response.body.includes("permanent-test-key"), false);
  assert.equal(requests.length, 2);
  assert.equal(
    requests[1].url,
    "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent",
  );
  assert.equal(requests[1].options.headers["x-goog-api-key"], "permanent-test-key");
  const providerBody = JSON.parse(requests[1].options.body);
  assert.match(providerBody.contents[0].parts[0].text, /Maya and I discussed Project Atlas/);
  assert.equal(cached.key, `user-123:${notebookId}:turn-123:gemini/extract_graph/v2`);
  assert.deepEqual(cached.patch, body.patch);
});

test("clamps oversized provider descriptions before caching and returning them", async () => {
  const oversized = "x".repeat(1200);
  let cachedPatch;
  const handle = createExtractGraphHandler(
    dependencies({
      completeExtraction: async ({ patch }) => {
        cachedPatch = patch;
        return { status: "completed", patch };
      },
      fetchImpl: async (url) => {
        if (String(url).includes("/rest/v1/notebooks")) {
          return { ok: true, json: async () => [{ id: notebookId }] };
        }
        return {
          ok: true,
          status: 200,
          json: async () => ({
            candidates: [
              {
                content: {
                  parts: [
                    {
                      functionCall: {
                        name: "extract_graph",
                        args: {
                          entities: [
                            { name: "Project Atlas", type: "project", description: oversized },
                          ],
                          relations: [],
                          supersedes: [],
                        },
                      },
                    },
                  ],
                },
              },
            ],
          }),
        };
      },
    }),
  );

  const response = await handle(requestEvent());
  const patch = JSON.parse(response.body).patch;
  const description = patch.entities[0].description;

  assert.equal(response.statusCode, 200);
  assert.equal(description.length, 1000);
  assert.equal(description.endsWith("…"), true);
  assert.deepEqual(cachedPatch, patch);
});

test("clamps legacy context descriptions before request validation", async () => {
  const oversized = "z".repeat(1200);
  let providerBody;
  const handle = createExtractGraphHandler(
    dependencies({
      fetchImpl: async (url, options) => {
        if (String(url).includes("/rest/v1/notebooks")) {
          return { ok: true, json: async () => [{ id: notebookId }] };
        }
        providerBody = JSON.parse(options.body);
        return {
          ok: true,
          status: 200,
          json: async () => ({
            candidates: [
              {
                content: {
                  parts: [
                    {
                      functionCall: {
                        name: "extract_graph",
                        args: { entities: [], relations: [], supersedes: [] },
                      },
                    },
                  ],
                },
              },
            ],
          }),
        };
      },
    }),
  );
  const event = requestEvent();
  const body = JSON.parse(event.body);
  body.context.entities[0].description = oversized;
  event.body = JSON.stringify(body);

  const response = await handle(event);
  const prompt = providerBody.contents[0].parts[0].text;

  assert.equal(response.statusCode, 200);
  assert.equal(prompt.includes(oversized), false);
  assert.equal(prompt.includes(`${"z".repeat(999)}…`), true);
});

test("clamps oversized descriptions in cached legacy patches", async () => {
  const patch = {
    entities: [
      { name: "Project Atlas", type: "project", description: "c".repeat(1200) },
    ],
    relations: [],
    supersedes: [],
  };
  const handle = createExtractGraphHandler(
    dependencies({
      acquireExtraction: async () => ({ status: "completed", patch }),
    }),
  );

  const response = await handle(requestEvent());
  const description = JSON.parse(response.body).patch.entities[0].description;

  assert.equal(response.statusCode, 200);
  assert.equal(description.length, 1000);
  assert.equal(description.endsWith("…"), true);
});

test("returns a cached patch without reading the credential or calling Gemini", async () => {
  const patch = {
    entities: [{ name: "Atlas", type: "project" }],
    relations: [],
    supersedes: [],
  };
  let credentialRead = false;
  let requests = 0;
  const handle = createExtractGraphHandler(
    dependencies({
      acquireExtraction: async () => ({ status: "completed", patch }),
      getPermanentCredential: async () => {
        credentialRead = true;
        return "permanent-test-key";
      },
      fetchImpl: async (url) => {
        requests += 1;
        assert.match(String(url), /rest\/v1\/notebooks/);
        return { ok: true, json: async () => [{ id: notebookId }] };
      },
    }),
  );

  const response = await handle(requestEvent());

  assert.equal(response.statusCode, 200);
  assert.deepEqual(JSON.parse(response.body), { patch });
  assert.equal(requests, 1);
  assert.equal(credentialRead, false);
});

test("does not repeat the Gemini call within one request when completion persistence fails", async () => {
  let requests = 0;
  const handle = createExtractGraphHandler(
    dependencies({
      completeExtraction: async () => {
        throw new Error("cache unavailable");
      },
      fetchImpl: async () => {
        requests += 1;
        if (requests === 1) {
          return { ok: true, json: async () => [{ id: notebookId }] };
        }
        return {
          ok: true,
          status: 200,
          json: async () => ({
            candidates: [
              {
                content: {
                  parts: [
                    {
                      functionCall: {
                        name: "extract_graph",
                        args: { entities: [], relations: [], supersedes: [] },
                      },
                    },
                  ],
                },
              },
            ],
          }),
        };
      },
    }),
  );

  const response = await handle(requestEvent());

  assert.equal(response.statusCode, 503);
  assert.equal(requests, 2);
});

test("retries a transient completion write without calling Gemini again", async () => {
  let providerCalls = 0;
  let completionAttempts = 0;
  const patch = { entities: [], relations: [], supersedes: [] };
  const handle = createExtractGraphHandler(
    dependencies({
      completeExtraction: async () => {
        completionAttempts += 1;
        if (completionAttempts === 1) throw new Error("temporary DynamoDB failure");
        return { status: "completed", patch };
      },
      fetchImpl: async (url) => {
        if (String(url).includes("/rest/v1/notebooks")) {
          return { ok: true, json: async () => [{ id: notebookId }] };
        }
        providerCalls += 1;
        return {
          ok: true,
          status: 200,
          json: async () => ({
            candidates: [{
              content: { parts: [{
                functionCall: { name: "extract_graph", args: patch },
              }] },
            }],
          }),
        };
      },
    }),
  );

  const response = await handle(requestEvent());

  assert.equal(response.statusCode, 200);
  assert.equal(providerCalls, 1);
  assert.equal(completionAttempts, 2);
});

test("overlapping retries share one canonical extraction", async () => {
  const store = inMemoryExtractionStore();
  let releaseProvider;
  const providerBarrier = new Promise((resolve) => {
    releaseProvider = resolve;
  });
  let providerCalls = 0;
  const patch = {
    entities: [{ name: "Maya", type: "person" }],
    relations: [],
    supersedes: [],
  };
  const handle = createExtractGraphHandler(
    dependencies({
      ...store,
      newOwnerToken: (() => {
        let sequence = 0;
        return () => `owner-${++sequence}`;
      })(),
      fetchImpl: async (url) => {
        if (String(url).includes("/rest/v1/notebooks")) {
          return { ok: true, json: async () => [{ id: notebookId }] };
        }
        providerCalls += 1;
        await providerBarrier;
        return {
          ok: true,
          status: 200,
          json: async () => ({
            candidates: [{
              content: { parts: [{
                functionCall: { name: "extract_graph", args: patch },
              }] },
            }],
          }),
        };
      },
    }),
  );

  const first = handle(requestEvent());
  await new Promise((resolve) => setImmediate(resolve));
  const overlapping = await handle(requestEvent());

  assert.equal(overlapping.statusCode, 409);
  assert.deepEqual(JSON.parse(overlapping.body), {
    status: "rejected",
    code: "inProgress",
    retryAfterMs: 250,
  });

  releaseProvider();
  const completed = await first;
  const retried = await handle(requestEvent());

  assert.equal(completed.statusCode, 200);
  assert.deepEqual(JSON.parse(retried.body), { patch });
  assert.equal(providerCalls, 1);
});

test("rejects reuse of a turn identity with different extraction input", async () => {
  const store = inMemoryExtractionStore();
  const patch = { entities: [], relations: [], supersedes: [] };
  const handle = createExtractGraphHandler(
    dependencies({
      ...store,
      fetchImpl: async (url) => {
        if (String(url).includes("/rest/v1/notebooks")) {
          return { ok: true, json: async () => [{ id: notebookId }] };
        }
        return {
          ok: true,
          status: 200,
          json: async () => ({
            candidates: [{
              content: { parts: [{
                functionCall: { name: "extract_graph", args: patch },
              }] },
            }],
          }),
        };
      },
    }),
  );

  assert.equal((await handle(requestEvent())).statusCode, 200);
  const reused = await handle(requestEvent({ text: "Maya moved to Berlin." }));

  assert.equal(reused.statusCode, 409);
  assert.deepEqual(JSON.parse(reused.body), {
    status: "rejected",
    code: "requestIdReused",
  });
});

test("allows rebuilt derived context to recover the same immutable turn", async () => {
  const store = inMemoryExtractionStore();
  const patch = { entities: [], relations: [], supersedes: [] };
  let providerCalls = 0;
  const handle = createExtractGraphHandler(
    dependencies({
      ...store,
      fetchImpl: async (url) => {
        if (String(url).includes("/rest/v1/notebooks")) {
          return { ok: true, json: async () => [{ id: notebookId }] };
        }
        providerCalls += 1;
        return {
          ok: true,
          status: 200,
          json: async () => ({
            candidates: [{
              content: { parts: [{
                functionCall: { name: "extract_graph", args: patch },
              }] },
            }],
          }),
        };
      },
    }),
  );

  assert.equal((await handle(requestEvent())).statusCode, 200);
  const rebuiltContext = requestEvent();
  const body = JSON.parse(rebuiltContext.body);
  body.context.recentConversation = [];
  rebuiltContext.body = JSON.stringify(body);
  const recovered = await handle(rebuiltContext);

  assert.deepEqual(JSON.parse(recovered.body), { patch });
  assert.equal(providerCalls, 1);
});

test("a stale lease owner returns the newer owner's canonical patch", async () => {
  const stalePatch = {
    entities: [{ name: "Maya", type: "person", description: "stale" }],
    relations: [],
    supersedes: [],
  };
  const canonicalPatch = {
    entities: [{ name: "Maya", type: "person", description: "canonical" }],
    relations: [],
    supersedes: [],
  };
  let releaseStaleProvider;
  const staleProviderBarrier = new Promise((resolve) => {
    releaseStaleProvider = resolve;
  });
  let providerCalls = 0;
  let canonical;
  const handle = createExtractGraphHandler(
    dependencies({
      newOwnerToken: (() => {
        let sequence = 0;
        return () => `owner-${++sequence}`;
      })(),
      acquireExtraction: async () => ({ status: "acquired" }),
      completeExtraction: async ({ ownerToken, patch }) => {
        if (ownerToken === "owner-2") canonical = patch;
        return { status: "completed", patch: canonical ?? patch };
      },
      fetchImpl: async (url) => {
        if (String(url).includes("/rest/v1/notebooks")) {
          return { ok: true, json: async () => [{ id: notebookId }] };
        }
        providerCalls += 1;
        const patch = providerCalls === 1 ? stalePatch : canonicalPatch;
        if (providerCalls === 1) await staleProviderBarrier;
        return {
          ok: true,
          status: 200,
          json: async () => ({
            candidates: [{
              content: { parts: [{
                functionCall: { name: "extract_graph", args: patch },
              }] },
            }],
          }),
        };
      },
    }),
  );

  const stale = handle(requestEvent());
  await new Promise((resolve) => setImmediate(resolve));
  const takeover = await handle(requestEvent());
  releaseStaleProvider();
  const staleResult = await stale;

  assert.deepEqual(JSON.parse(takeover.body), { patch: canonicalPatch });
  assert.deepEqual(JSON.parse(staleResult.body), { patch: canonicalPatch });
  assert.equal(providerCalls, 2);
});

test("rejects malformed extraction requests before checking notebook ownership", async () => {
  let requested = false;
  const handle = createExtractGraphHandler(
    dependencies({
      fetchImpl: async () => {
        requested = true;
        throw new Error("should not be called");
      },
    }),
  );

  const response = await handle(requestEvent({ text: " " }));

  assert.equal(response.statusCode, 400);
  assert.deepEqual(JSON.parse(response.body), { error: "invalidRequest" });
  assert.equal(requested, false);
});

test("rejects the legacy agent role at the canonical extraction seam", async () => {
  let requested = false;
  const handle = createExtractGraphHandler(
    dependencies({
      fetchImpl: async () => {
        requested = true;
        throw new Error("should not be called");
      },
    }),
  );

  const event = requestEvent();
  const body = JSON.parse(event.body);
  body.context.recentConversation = [{ role: "agent", text: "Legacy label" }];
  event.body = JSON.stringify(body);

  const response = await handle(event);

  assert.equal(response.statusCode, 400);
  assert.deepEqual(JSON.parse(response.body), { error: "invalidRequest" });
  assert.equal(requested, false);
});

// ── LM-63: a forgotten name never reaches Gemini ────────────────────────────

function geminiAndNotebook(providerBodies) {
  return async (url, options) => {
    if (String(url).includes("/rest/v1/notebooks")) {
      return { ok: true, json: async () => [{ id: notebookId }] };
    }
    providerBodies.push(options.body);
    return {
      ok: true,
      status: 200,
      json: async () => ({
        candidates: [
          {
            content: {
              parts: [
                {
                  functionCall: {
                    name: "extract_graph",
                    args: { entities: [], relations: [], supersedes: [] },
                  },
                },
              ],
            },
          },
        ],
      }),
    };
  };
}

function forgottenEvent() {
  return requestEvent({
    text: "someone called again about the marathon.",
    context: {
      entities: [{ id: "city-marathon", name: "City Marathon", type: "event" }],
      relations: [],
      recentConversation: [
        { role: "assistant", text: "How is someone?" },
        { role: "user", text: "Fine, someone is fine." },
      ],
      answeringFollowUp: { question: "Did someone run?", reason: "someone trains" },
    },
  });
}

/** Every request the handler makes, so a test can look at all of them. */
function recordingFetch(inner) {
  const calls = [];
  const fetchImpl = async (url, init = {}) => {
    calls.push({ url: String(url), method: init.method ?? "GET", init });
    return inner(url, init);
  };
  return { calls, fetchImpl };
}

test("LM-94: the Lambda reads and writes no text in the database: its only database request is the notebook id check", async () => {
  const providerBodies = [];
  const { calls, fetchImpl } = recordingFetch(geminiAndNotebook(providerBodies));
  const handle = createExtractGraphHandler(dependencies({ fetchImpl }));
  const response = await handle(forgottenEvent());
  assert.equal(response.statusCode, 200);
  const database = calls.filter((c) => c.url.startsWith("https://example.supabase.co"));
  assert.equal(database.length, 1, "one database request");
  assert.equal(database[0].method, "GET");
  const url = new URL(database[0].url);
  assert.equal(url.pathname, "/rest/v1/notebooks");
  assert.equal(url.searchParams.get("select"), "id", "an id, not a column of text");
  assert.equal(
    calls.some((c) => c.url.includes("/rpc/")),
    false,
    "no database function is called: no redaction, no fact keys, no snapshot, no save",
  );
  assert.equal(
    calls.filter((c) => !c.url.startsWith("https://example.supabase.co") && c.method !== "POST").length,
    0,
  );
});

test("LM-94: the text Gemini gets is the text the phone sent", async () => {
  const providerBodies = [];
  const handle = createExtractGraphHandler(
    dependencies({ fetchImpl: geminiAndNotebook(providerBodies) }),
  );
  await handle(forgottenEvent());
  assert.equal(providerBodies.length, 1);
  assert.match(providerBodies[0], /someone called again about the marathon/);
  assert.match(providerBodies[0], /Did someone run\?/);
});

test("LM-94: only version 3 is accepted; an older body is refused before anything is read", async () => {
  let touched = false;
  const handle = createExtractGraphHandler(
    dependencies({
      fetchImpl: async () => {
        touched = true;
        throw new Error("must not be called");
      },
    }),
  );
  for (const version of [undefined, 1, 2, 4, "3"]) {
    const event = requestEvent();
    const body = JSON.parse(event.body);
    if (version === undefined) delete body.version;
    else body.version = version;
    const response = await handle({ ...event, body: JSON.stringify(body) });
    assert.equal(response.statusCode, 400, `version ${String(version)}`);
    assert.deepEqual(JSON.parse(response.body), { error: "invalidRequest" });
  }
  assert.equal(touched, false);
});

const emptyPatchResponse = (patch) => ({
  ok: true,
  status: 200,
  json: async () => ({
    candidates: [{ content: { parts: [{ functionCall: { name: "extract_graph", args: patch } }] } }],
  }),
});

test("LM-102 extraction: the same turn id twice makes one model call and returns an identical patch", async () => {
  const store = inMemoryExtractionStore();
  const patch = { entities: [{ name: "Atlas", type: "project" }], relations: [], supersedes: [] };
  let modelCalls = 0;
  const handle = createExtractGraphHandler(
    dependencies({
      ...store,
      fetchImpl: async (url) => {
        if (String(url).includes("/rest/v1/notebooks")) {
          return { ok: true, json: async () => [{ id: notebookId }] };
        }
        modelCalls += 1;
        return emptyPatchResponse(patch);
      },
    }),
  );

  const first = await handle(requestEvent());
  const second = await handle(requestEvent());

  assert.equal(first.statusCode, 200);
  assert.equal(second.statusCode, 200);
  assert.equal(modelCalls, 1);
  assert.deepEqual(JSON.parse(second.body), JSON.parse(first.body));
});

test("LM-102 extraction: a changed input under the same turn id is refused without a model call", async () => {
  const store = inMemoryExtractionStore();
  let modelCalls = 0;
  const handle = createExtractGraphHandler(
    dependencies({
      ...store,
      fetchImpl: async (url) => {
        if (String(url).includes("/rest/v1/notebooks")) {
          return { ok: true, json: async () => [{ id: notebookId }] };
        }
        modelCalls += 1;
        return emptyPatchResponse({ entities: [], relations: [], supersedes: [] });
      },
    }),
  );

  assert.equal((await handle(requestEvent())).statusCode, 200);
  const reused = await handle(requestEvent({ text: "A different thing entirely." }));

  assert.equal(reused.statusCode, 409);
  assert.equal(modelCalls, 1);
});

test("LM-102 extraction: the cache key is ids only and the input hash is not the text", async () => {
  const text = "Maya and I discussed a very private matter.";
  const seen = [];
  const handle = createExtractGraphHandler(
    dependencies({
      acquireExtraction: async (args) => {
        seen.push(args);
        return { status: "completed", patch: { entities: [], relations: [], supersedes: [] } };
      },
    }),
  );

  await handle(requestEvent({ text }));

  assert.equal(seen.length, 1);
  assert.equal(seen[0].id, `user-123:${notebookId}:turn-123:gemini/extract_graph/v2`);
  assert.match(seen[0].inputHash, /^[0-9a-f]{64}$/);
  assert.ok(!JSON.stringify(seen[0]).includes("private matter"));
});

// EC-03: extraction also returns typed facts, recorded after the turn commits.

function geminiReturning(args, requests = []) {
  return async (url, options) => {
    requests.push({ url: String(url), options });
    if (String(url).includes("/rest/v1/notebooks")) {
      return { ok: true, json: async () => [{ id: notebookId }] };
    }
    return {
      ok: true,
      status: 200,
      json: async () => ({
        candidates: [{ content: { parts: [{ functionCall: { name: "extract_graph", args } }] } }],
      }),
    };
  };
}

test("the prompt asks for facts and the function declares them", () => {
  assert.match(granularPrompt, /FACTS/);
  assert.match(wikiPrompt, /FACTS/);
  const facts = extractGraphFunction.parameters.properties.facts;
  assert.equal(facts.type, "array");
  assert.deepEqual(facts.items.properties.status.enum, ["confirmed", "proposed", "cancelled"]);
  // Required (an empty list is fine): left optional, the model skips facts
  // whenever it already returned a relation for the same statement.
  assert.ok(extractGraphFunction.parameters.required.includes("facts"));
});

test("valid facts are returned; malformed ones are dropped without losing the turn", async () => {
  const handle = createExtractGraphHandler(
    dependencies({
      fetchImpl: geminiReturning({
        entities: [{ name: "savings goal", type: "concept" }],
        relations: [],
        supersedes: [],
        facts: [
          { entity: "savings goal", attribute: "Amount", valueNum: 8000, unit: "USD",
            status: "confirmed", previousValueNum: 5000 },
          { entity: "Priya", attribute: "moving_to", valueText: "Lisbon", status: "proposed",
            eventDate: "2026-12-01" },
          { entity: "savings goal", attribute: "amount", status: "confirmed" },
          { entity: "savings goal", attribute: "amount", valueNum: 1, status: "done" },
          { entity: "", attribute: "amount", valueNum: 1, status: "confirmed" },
          { entity: "savings goal", attribute: "amount", valueNum: 1, status: "confirmed",
            eventDate: "last tuesday" },
        ],
      }),
    }),
  );
  const response = await handle(requestEvent({ text: "I raised my savings goal from 5k to 8k." }));
  assert.equal(response.statusCode, 200);
  assert.deepEqual(JSON.parse(response.body).patch.facts, [
    { entity: "savings goal", attribute: "amount", valueNum: 8000, unit: "USD",
      status: "confirmed", previousValueNum: 5000 },
    { entity: "Priya", attribute: "moving_to", valueText: "Lisbon", status: "proposed",
      eventAt: "2026-12-01T12:00:00Z" },
  ]);
});

test("a patch with no facts keeps its old shape", async () => {
  const handle = createExtractGraphHandler(
    dependencies({
      fetchImpl: geminiReturning({ entities: [{ name: "Maya", type: "person" }], relations: [], facts: [] }),
    }),
  );
  const body = JSON.parse((await handle(requestEvent())).body);
  assert.equal("facts" in body.patch, false);
});

test("the model sees the fact keys the phone sent and when the turn was said", async () => {
  const requests = [];
  const calls = [];
  const handle = createExtractGraphHandler(
    dependencies({
      fetchImpl: (() => {
        const gemini = geminiReturning({ entities: [], relations: [] }, requests);
        return async (url, init) => {
          calls.push(String(url));
          return gemini(url, init);
        };
      })(),
    }),
  );
  await handle(
    requestEvent({
      spokenAt: "2026-11-22T17:23:00-05:00",
      factKeys: [{ entityId: "maya", attribute: "favourite_food", unit: null }],
    }),
  );
  // The keys come in the request: the Lambda does not look them up.
  assert.equal(calls.some((url) => url.includes("list_memory_fact_keys")), false);
  const text = JSON.parse(requests.at(-1).options.body).contents[0].parts[0].text;
  assert.match(text, /EXISTING FACT KEYS[^]*Maya\.favourite_food/);
  assert.match(text, /SAID AT: 2026-11-22 \(Sunday\)/);
});

test("a request with no fact keys still extracts, and shows none", async () => {
  const requests = [];
  const handle = createExtractGraphHandler(
    dependencies({ fetchImpl: geminiReturning({ entities: [], relations: [] }, requests) }),
  );
  const response = await handle(requestEvent());
  assert.equal(response.statusCode, 200);
  const text = JSON.parse(requests.at(-1).options.body).contents[0].parts[0].text;
  assert.match(text, /EXISTING FACT KEYS[^]*\(none yet\)/);
});

test("malformed fact keys are refused as a bad request", async () => {
  const handle = createExtractGraphHandler(dependencies());
  for (const factKeys of [
    "maya",
    [{ attribute: "x" }],
    [{ entityId: "maya", attribute: "" }],
    [{ entityId: "maya", attribute: "x".repeat(81) }],
    Array.from({ length: 61 }, () => ({ entityId: "maya", attribute: "a" })),
  ]) {
    const response = await handle(requestEvent({ factKeys }));
    assert.equal(response.statusCode, 400);
  }
});

test("spokenAt must be a date when given", async () => {
  const handle = createExtractGraphHandler(dependencies());
  const response = await handle(requestEvent({ spokenAt: "yesterday" }));
  assert.equal(response.statusCode, 400);
});

test("placeholder previous values are dropped, never stored as history", async () => {
  const handle = createExtractGraphHandler(
    dependencies({
      fetchImpl: geminiReturning({
        entities: [{ name: "savings goal", type: "concept" }],
        relations: [],
        facts: [
          { entity: "savings goal", attribute: "amount", valueNum: 6000, status: "confirmed",
            previousValueText: "unknown" },
          { entity: "rent", attribute: "amount", valueNum: 1700, status: "confirmed",
            previousValueNum: 1700 },
          { entity: "city", attribute: "name", valueText: "Lisbon", status: "confirmed",
            previousValueText: "N/A" },
        ],
      }),
    }),
  );
  const facts = JSON.parse((await handle(requestEvent({ text: "I bumped it up to 6k." }))).body).patch.facts;
  assert.equal(facts.some((f) => "previousValueText" in f || "previousValueNum" in f), false);
});
