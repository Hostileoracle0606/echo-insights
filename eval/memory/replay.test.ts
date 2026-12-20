// Runs under vitest with eval/memory/vite.config.ts (the TS app modules need
// the repo's @ alias): npx vitest run --config eval/memory/vite.config.ts
import { describe, expect, it } from "vitest";
import { BudgetExhausted, createBudget, providerFetch } from "./budget.mjs";
import { replayScenario } from "./replay";

const SUPABASE = "http://127.0.0.1:55321";
const scenario = {
  id: "job-change-decided",
  category: "changing_facts",
  sessions: [
    { turns: ["I might leave Northwind, the commute is killing me."] },
    { turns: ["Talked it over with Priya Raman. I decided to stay at Northwind."] },
  ],
  actions: [{ after_session: 1, kind: "forget", name: "Northwind" }],
  probes: [{ ask: "x", expect_retrieved: ["Northwind"] }],
};

function fakeBackend({ relationTo }: { relationTo?: string } = {}) {
  const events: string[] = [];
  const expectedRevisions: number[] = [];
  // One notebook per session, as the app opens them: each holds its own rows.
  const notebooks: Array<{ id: string; title: string; revision: number; entities: Record<string, any> }> = [];
  const turnNotebooks: string[] = [];
  const byId = (id: string) => notebooks.find((n) => n.id === id)!;
  const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status });
  const realFetch = async (input: string | URL, init?: RequestInit) => {
    const url = new URL(String(input));
    const body = init?.body ? JSON.parse(String(init.body)) : undefined;
    if (url.hostname === "generativelanguage.googleapis.com") {
      events.push("extract");
      return json({
        candidates: [{ content: { parts: [{ functionCall: { name: "extract_graph", args: {
          entities: [{ name: "Northwind", type: "organization", description: "Where the user works." }],
          relations: relationTo ? [{ source: "Northwind", target: relationTo, label: "near" }] : [], supersedes: [],
        } } }] } }],
      });
    }
    const path = url.pathname;
    if (path === "/auth/v1/user") return json({ id: "user-1" });
    if (path === "/rest/v1/notebooks" && init?.method === "POST") {
      const id = `00000000-0000-4000-8000-00000000000${notebooks.length + 1}`;
      notebooks.push({ id, title: body.title, revision: 0, entities: {} });
      events.push("notebook");
      return json([{ id, revision: 0 }], 201);
    }
    if (path === "/rest/v1/notebooks") return json(notebooks.map((n) => ({ id: n.id })));
    if (path === "/rest/v1/conversation_turns") {
      // As lib/services/transcript_store.dart saves: insert-only, owner from the column default.
      const prefer = new Headers(init?.headers).get("prefer");
      events.push(prefer === "resolution=ignore-duplicates" && !("user_id" in body) ? "turn" : `bad-turn:${prefer}`);
      turnNotebooks.push(body.notebook_id);
      return new Response(null, { status: 201 });
    }
    if (path === "/rest/v1/rpc/redact_forgotten_text") return json(body.p_text);
    if (path === "/rest/v1/rpc/get_notebook_snapshot") {
      const nb = byId(body.p_notebook_id);
      return json({ notebookId: nb.id, revision: nb.revision,
        state: { entries: [], entities: nb.entities, relations: {}, followUps: [], askedQuestions: [] } });
    }
    if (path === "/rest/v1/rpc/get_user_graph") {
      // The user's merged memory across notebooks (user_entities), as the app's memory controls see it.
      const merged = new Map<string, any>();
      for (const nb of notebooks) for (const e of Object.values(nb.entities)) merged.set(e.id, e);
      return json({ entities: [...merged.values()].map((e) => ({ id: e.id, name: e.name, type: e.type })), relations: [] });
    }
    if (path === "/rest/v1/rpc/commit_notebook") {
      events.push("commit");
      const nb = byId(body.p_notebook_id);
      const known = new Set([...Object.keys(nb.entities), ...body.p_change.entities.map((e: { id: string }) => e.id)]);
      if (body.p_change.relations.some((r: { source: string; target: string }) => !known.has(r.source) || !known.has(r.target))) {
        return json({ status: "rejected", code: "invalidChange" });
      }
      expectedRevisions.push(body.p_expected_revision);
      for (const e of body.p_change.entities) nb.entities[e.id] = e;
      nb.revision += 1;
      return json({ status: "committed", requestId: body.p_request_id, revision: nb.revision, ids: {} });
    }
    if (path === "/rest/v1/rpc/forget_entity") { events.push(`forget:${body.p_entity_id}`); return json({ forgotten: true }); }
    return json({ message: `unhandled ${path}` }, 404);
  };
  return { events, expectedRevisions, notebooks, turnNotebooks, realFetch };
}

const env = { supabaseUrl: SUPABASE, anonKey: "anon", user: { id: "user-1", token: "user-token" }, geminiKey: "test-key" };

describe("replayScenario", () => {
  it("extracts and commits once per turn, in revision order, and forgets after session 1", async () => {
    const backend = fakeBackend();
    const fetchImpl = providerFetch({ realFetch: backend.realFetch, budget: createBudget(10),
      providerHosts: ["generativelanguage.googleapis.com"], supabaseUrl: SUPABASE });
    let paced = 0;
    const pace = fetchImpl.pace;
    fetchImpl.pace = async () => { paced += 1; await pace(); };
    let snapshotted = 0;
    const result = await replayScenario({ scenario, env, fetchImpl,
      takeSnapshot: async () => { snapshotted += 1; return { version: 1 } as never; } });
    expect(backend.events.filter((e) => e === "extract")).toHaveLength(2);
    // Each session commits to its own new notebook, so each starts at revision 0.
    expect(backend.expectedRevisions).toEqual([0, 0]);
    expect(backend.events).toEqual(["notebook", "turn", "extract", "commit", "forget:northwind",
      "notebook", "turn", "extract", "commit"]);
    expect(snapshotted).toBe(1);
    expect(paced).toBe(2);
    expect(result.meta.providerCalls).toBe(2);
    expect(result.meta.actions).toEqual([{ after_session: 1, kind: "forget", name: "Northwind", entityId: "northwind", outcome: "applied" }]);
  });

  it("throws BudgetExhausted mid-scenario without taking a snapshot", async () => {
    const backend = fakeBackend();
    const fetchImpl = providerFetch({ realFetch: backend.realFetch, budget: createBudget(1),
      providerHosts: ["generativelanguage.googleapis.com"], supabaseUrl: SUPABASE });
    let snapshotted = 0;
    await expect(replayScenario({ scenario, env, fetchImpl,
      takeSnapshot: async () => { snapshotted += 1; return { version: 1 } as never; } }))
      .rejects.toBeInstanceOf(BudgetExhausted);
    expect(snapshotted).toBe(0);
    expect(backend.events.filter((e) => e === "extract")).toHaveLength(1);
  });

  it("keeps a turn whose relation names an endpoint the model did not declare", async () => {
    const backend = fakeBackend({ relationTo: "Harbor Street" });
    const fetchImpl = providerFetch({ realFetch: backend.realFetch, budget: createBudget(10),
      providerHosts: ["generativelanguage.googleapis.com"], supabaseUrl: SUPABASE });
    let snapshotted = 0;
    const result = await replayScenario({ scenario, env, fetchImpl,
      takeSnapshot: async () => { snapshotted += 1; return {} as never; } });
    expect(snapshotted).toBe(1);
    expect(backend.events.filter((e) => e === "extract")).toHaveLength(2);
    // mergeExtraction declares Harbor Street (PR #56), so commit_notebook accepts both turns.
    expect(result.meta.lostTurns).toEqual([]);
    expect(backend.events.filter((e) => e === "commit")).toHaveLength(2);
  });

  it("opens one notebook per session, as the app does, so a new session's extraction starts from an empty notebook", async () => {
    const backend = fakeBackend();
    const fetchImpl = providerFetch({ realFetch: backend.realFetch, budget: createBudget(10),
      providerHosts: ["generativelanguage.googleapis.com"], supabaseUrl: SUPABASE });
    const before: Array<Record<string, unknown>> = [];
    const result = await replayScenario({ scenario: { ...scenario, actions: [] }, env, fetchImpl,
      takeSnapshot: async () => ({ version: 2 }) as never,
      onTurn: (turn) => { before.push(turn.before.entities); } });
    expect(backend.notebooks.map((n) => n.title)).toEqual(["memory eval: job-change-decided s1", "memory eval: job-change-decided s2"]);
    expect(backend.turnNotebooks).toEqual(backend.notebooks.map((n) => n.id));
    // lib/providers/journal_provider.dart adopts the new notebook's own snapshot
    // (empty), so session 2's extraction context holds nothing from session 1.
    expect(before).toEqual([{}, {}]);
    expect(result.notebookIds).toEqual(backend.notebooks.map((n) => n.id));
  });

  it("resolves a scripted action against the user's merged memory, not only the session's notebook", async () => {
    const backend = fakeBackend();
    const fetchImpl = providerFetch({ realFetch: backend.realFetch, budget: createBudget(10),
      providerHosts: ["generativelanguage.googleapis.com"], supabaseUrl: SUPABASE });
    const result = await replayScenario({
      scenario: { ...scenario, actions: [{ after_session: 2, kind: "forget", name: "Northwind" }],
        sessions: [scenario.sessions[0], { turns: [] }] },
      env, fetchImpl, takeSnapshot: async () => ({ version: 2 }) as never });
    // Session 2's notebook is empty; Northwind lives in session 1's.
    expect(result.meta.actions).toEqual([{ after_session: 2, kind: "forget", name: "Northwind", entityId: "northwind", outcome: "applied" }]);
  });
});
