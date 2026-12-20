import { assertEquals, assert } from "https://deno.land/std@0.224.0/assert/mod.ts";
import { buildContext } from "./context.ts";
import type { RetrievalResult } from "../_shared/graphloop/types.ts";

Deno.test("buildContext emits entities + relations, never a Sources section", () => {
  const result: RetrievalResult = {
    entities: [
      { id: "maya", name: "Maya", type: "person", metadata: {}, mentions: 3, firstSeen: "2026-01-01T00:00:00Z", lastSeen: "2026-01-02T00:00:00Z", description: "a friend" },
      { id: "atlas", name: "Atlas", type: "project", metadata: {}, mentions: 2, firstSeen: "2026-01-01T00:00:00Z", lastSeen: "2026-01-02T00:00:00Z" },
    ],
    relations: [
      { id: "r1", source: "maya", target: "atlas", label: "works_on", metadata: {}, createdAt: "2026-01-02T00:00:00Z" },
    ],
    entries: [
      { id: "e1", text: "SENTINEL_SECRET maya is on atlas", createdAt: "2026-01-02T00:00:00Z", entityIds: ["maya", "atlas"], relationIds: ["r1"] },
    ],
    seeds: ["maya"],
    context: "ignored — packer output is not trusted",
  };
  const ctx = buildContext(result);
  assert(ctx.includes("## Entities"));
  assert(ctx.includes("Maya (person)"));
  assert(ctx.includes("Maya --works_on--> Atlas"));
  assert(!ctx.includes("## Sources"), "must not include a Sources section");
  assert(!ctx.includes("SENTINEL_SECRET"), "must not include verbatim entry text");
});

Deno.test("buildContext falls back to the (source-free) global context when no entities", () => {
  const result: RetrievalResult = {
    entities: [], relations: [], entries: [], seeds: [],
    communities: [{ id: 0, label: "area", entityIds: ["a"], size: 1, topEntities: ["A"] }],
    context: "## Relevant areas of memory\n- area (1 entities): A",
  };
  const ctx = buildContext(result);
  assertEquals(ctx, "## Relevant areas of memory\n- area (1 entities): A");
});

Deno.test("buildContext leaves out a bare entity: no description, fact or relation, mentioned once", () => {
  const e = (id: string, mentions: number, description?: string) =>
    ({ id, name: id, type: "concept" as const, metadata: {}, mentions, firstSeen: "", lastSeen: "", description });
  const result: RetrievalResult = {
    entities: [e("rachel", 4, "former manager"), e("women", 1), e("team", 1), e("goal", 1)],
    relations: [{ id: "r1", source: "rachel", target: "team", label: "manages", metadata: {}, createdAt: "" }],
    entries: [], seeds: [], context: "",
  };
  const ctx = buildContext(result, { lines: ["- Goal amount: 7000"], entityIds: new Set(["goal"]) });
  assert(ctx.includes("- rachel (concept)"));
  assert(ctx.includes("- team (concept)"), "kept: it is in a relation");
  assert(ctx.includes("- goal (concept)"), "kept: it has a fact");
  assert(!ctx.includes("- women"), "bare entity left out");
  assert(ctx.includes("## Facts"));
  assert(ctx.includes("- Goal amount: 7000"));
});
