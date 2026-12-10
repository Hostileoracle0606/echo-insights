/**
 * Trace where an answer lives (or gets lost) for chosen LongMemEval questions:
 *   npx vite-node --config eval/memory/vite.config.ts eval/longmemeval/trace.ts -- --data <oracle.json> --ids a,b,c
 * Prints, per answer-bearing turn, what extraction produced and whether it committed; then the user's
 * merged memory (entities with descriptions) and the context retrieve-memory returned for the question.
 */
import { readFileSync, writeFileSync } from "node:fs";
import { createBudget, providerFetch } from "../memory/budget.mjs";
import { embedNotebook } from "../memory/probe.mjs";
import { PROVIDER_HOSTS, replayScenario } from "../memory/replay";
import { localStack, withUser } from "../memory/stack.mjs";
import { toScenario } from "./slice.mjs";

const args = process.argv.slice(2);
const flag = (n: string) => { const i = args.indexOf(n); return i >= 0 ? args[i + 1] : undefined; };
const env = process.env;
const stack = localStack(env)!;
const geminiKey = env.GEMINI_API_KEY!.trim();
const fetchImpl = providerFetch({ budget: createBudget(120), providerHosts: PROVIDER_HOSTS, supabaseUrl: stack.url, minIntervalMs: 300 });
const data = JSON.parse(readFileSync(flag("--data")!, "utf8"));
const ids = flag("--ids")!.split(",");
const out: any[] = [];

for (const id of ids) {
  const item = data.find((x: any) => x.question_id === id);
  const scenario = toScenario(item);
  const answerTurns = new Set<string>();
  item.haystack_sessions.forEach((s: any[], i: number) => s.filter((t) => t.role === "user").forEach((t, j) => { if (t.has_answer) answerTurns.add(`s${i + 1}-t${j + 1}`); }));
  const turns: any[] = [];
  const { value } = await withUser(stack, async (user: any) => {
    const replay: any = await replayScenario({
      scenario: { id: scenario.id, sessions: scenario.sessions.map((s) => ({ turns: s.turns })) } as any,
      env: { supabaseUrl: stack.url, anonKey: stack.anonKey, user, geminiKey }, fetchImpl, takeSnapshot: async () => null,
      onTurn: (t: any) => {
        const key = t.turnId.replace(/^.*-(s\d+-t\d+)$/, "$1");
        if (!answerTurns.has(key)) return;
        turns.push({ turn: key, text: t.text.slice(0, 300), commit: t.commit?.status ?? `extraction ${t.extractionStatus}`,
          entities: (t.patch?.entities ?? []).map((e: any) => `${e.name}: ${e.description ?? ""}`),
          relations: (t.patch?.relations ?? []).map((r: any) => `${r.source} --${r.label}--> ${r.target}`), facts: t.patch?.facts ?? [] });
      },
    });
    for (const nb of replay.notebookIds) await embedNotebook({ url: stack.url, secret: env.EMBED_INTERNAL_SECRET, notebookId: nb });
    const h = { apikey: stack.anonKey, authorization: `Bearer ${user.token}`, "content-type": "application/json" };
    const graph: any = await (await fetch(`${stack.url}/rest/v1/rpc/get_user_graph`, { method: "POST", headers: h, body: JSON.stringify({ p_types: null, p_limit: 2000 }) })).json();
    const r: any = await (await fetch(`${stack.url}/functions/v1/retrieve-memory`, { method: "POST", headers: h,
      body: JSON.stringify({ scope: "user", notebookId: replay.notebookIds.at(-1), query: item.question }) })).json();
    return { memory: (graph.entities ?? []).map((e: any) => `${e.name}: ${e.description ?? ""}`), context: r.context ?? "" };
  });
  out.push({ id, question: item.question, gold: String(item.answer), turns, ...value });
}
writeFileSync(flag("--out") ?? "trace.json", `${JSON.stringify(out, null, 2)}\n`);
console.log(`traced ${out.length}; Gemini calls ${fetchImpl.stopReason ? "" : ""}`);
process.exit(0);
