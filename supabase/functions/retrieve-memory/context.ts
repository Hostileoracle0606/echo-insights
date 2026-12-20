import type { RetrievalResult } from "../_shared/graphloop/types.ts";

/** Stored facts for the selected entities, already rendered (fact-answers.ts factLines). */
export type ContextFacts = { lines: string[]; entityIds: Set<string> };

const NO_FACTS: ContextFacts = { lines: [], entityIds: new Set() };

/**
 * Build the LLM-facing context from a RetrievalResult using entities + relations
 * (+ stored facts) ONLY. graphloop's own packContext appends verbatim journal entries as a
 * "## Sources" section; we never emit that. When there are no seed entities,
 * retrieve() returns a source-free global/community context which we pass through.
 *
 * A bare entity (no description, no fact, in no relation, mentioned once) says nothing
 * but its name, and crowds the context: a short, precise context is what lets the model
 * see that something was never said (Graphiti's strength on "I don't know"). It is left out.
 */
export function buildContext(result: RetrievalResult, facts: ContextFacts = NO_FACTS): string {
  if (result.entities.length === 0) return result.context; // global/empty: source-free by construction
  const byId = new Map(result.entities.map((e) => [e.id, e]));
  const linked = new Set(result.relations.flatMap((r) => [r.source, r.target]));
  const kept = result.entities.filter((e) =>
    e.description || facts.entityIds.has(e.id) || linked.has(e.id) || e.mentions > 1
  );
  const out: string[] = ["## Entities"];
  for (const e of kept) {
    const desc = e.description ? `: ${e.description}` : "";
    out.push(`- ${e.name} (${e.type})${desc} [mentions: ${e.mentions}]`);
  }
  if (facts.lines.length) {
    out.push("## Facts (newest value first; earlier values with when they were true)");
    out.push(...facts.lines);
  }
  if (result.relations.length) {
    out.push("## Relations");
    for (const r of result.relations) {
      const s = byId.get(r.source)?.name ?? r.source;
      const t = byId.get(r.target)?.name ?? r.target;
      out.push(`- ${s} --${r.label}--> ${t}`);
    }
  }
  return out.join("\n");
}
