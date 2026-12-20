/**
 * LongMemEval slice through Lumen's real memory path (local Supabase only):
 *   npx vite-node --config eval/memory/vite.config.ts eval/longmemeval/run.ts -- --data <longmemeval_oracle.json> [--update 20] [--abstain 10] [--budget 450]
 * Per question, as a fresh throwaway user: replay every history session as its own notebook (extraction Lambda
 * in-process, real gemini-2.5-flash), embed, ask retrieve-memory in user scope (the live recall path), let
 * Gemini answer with the production Live prompt and that context, then score by code (slice.mjs).
 * Needs: source eval/privacy/local-env.sh, functions served with EMBED_INTERNAL_SECRET, GEMINI_API_KEY (paid key).
 */
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import { BudgetExhausted, createBudget, providerFetch } from "../memory/budget.mjs";
import { embedNotebook } from "../memory/probe.mjs";
import { PROVIDER_HOSTS, replayScenario } from "../memory/replay";
import { localStack, withUser } from "../memory/stack.mjs";
import { answerWithTool } from "./answer";
import { scoreItem, selectSlice, toScenario } from "./slice.mjs";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "../..");
const args = process.argv.slice(2);
const flag = (name: string, d?: string) => { const i = args.indexOf(name); return i >= 0 ? args[i + 1] : d; };
const env = process.env;

const dataPath = flag("--data");
const stack = localStack(env);
const geminiKey = env.GEMINI_API_KEY?.trim() ?? "";
if (!dataPath || !stack || !geminiKey || !env.EMBED_INTERNAL_SECRET) {
  console.error("longmemeval: needs --data, a local stack (eval/privacy/local-env.sh), GEMINI_API_KEY and EMBED_INTERNAL_SECRET");
  process.exit(2);
}
const budget = createBudget(Number(flag("--budget", "450")));
const fetchImpl = providerFetch({ budget, providerHosts: PROVIDER_HOSTS, supabaseUrl: stack.url, minIntervalMs: 300 });
const slice = selectSlice(JSON.parse(readFileSync(dataPath, "utf8")), { update: Number(flag("--update", "20")), abstain: Number(flag("--abstain", "10")) });
const outDir = join(root, "eval/results", `${new Date().toISOString().slice(0, 10)}-longmemeval`);
mkdirSync(outDir, { recursive: true });

const rows: any[] = [];
try {
  for (const item of slice) {
    const scenario = toScenario(item);
    try {
      const { value } = await withUser(stack, async (user: { id: string; token: string }) => {
        const replay: any = await replayScenario({
          scenario: { id: scenario.id, sessions: scenario.sessions.map((s) => ({ turns: s.turns })) } as any,
          env: { supabaseUrl: stack.url, anonKey: stack.anonKey, user, geminiKey }, fetchImpl, takeSnapshot: async () => null,
        });
        for (const id of replay.notebookIds) await embedNotebook({ url: stack.url, secret: env.EMBED_INTERNAL_SECRET, notebookId: id });
        const retrieve = async (query: string) => {
          const r = await fetch(`${stack.url}/functions/v1/retrieve-memory`, {
            method: "POST",
            headers: { apikey: stack.anonKey, authorization: `Bearer ${user.token}`, "content-type": "application/json" },
            body: JSON.stringify({ scope: "user", notebookId: replay.notebookIds.at(-1), query }),
            signal: AbortSignal.timeout(60_000),
          });
          const b: any = await r.json().catch(() => ({}));
          if (!r.ok) throw new Error(`retrieve-memory → ${r.status}`);
          return { context: b.context ?? "", quotes: b.quotes ?? [] };
        };
        const reply = await answerWithTool({ question: item.question, retrieve, geminiKey, fetchImpl });
        const body = { context: reply.context };
        return { context: body.context ?? "", answer: reply.text, lostTurns: replay.meta.lostTurns.length, turns: replay.meta.turns };
      });
      const verdict = scoreItem({ ...item, abstain: item.question_id.endsWith("_abs"), answer: String(item.answer) }, value);
      rows.push({ ...verdict, type: item.question_type, question: item.question, gold: String(item.answer), lumenAnswer: value.answer, lostTurns: value.lostTurns, turns: value.turns, contextChars: value.context.length });
      console.log(`${item.question_id}: ${verdict.review ? "review" : verdict.answerCorrect ? "correct" : "wrong"}${verdict.inContext === false ? " (answer not in context)" : ""}`);
    } catch (e) {
      if (e instanceof BudgetExhausted) throw e;
      rows.push({ questionId: item.question_id, error: (e as Error).message });
      console.log(`${item.question_id}: error ${(e as Error).message}`);
    }
  }
} catch (e) {
  console.log(`stopped: ${(e as Error).message}`);
} finally {
  const scored = rows.filter((r) => !r.error && !r.review);
  const ku = scored.filter((r) => !r.abstain);
  const ab = scored.filter((r) => r.abstain);
  const summary = {
    source: "xiaowu0162/longmemeval-cleaned longmemeval_oracle.json (MIT); oracle histories only, no distractor sessions",
    path: "per-session notebooks, retrieve-memory scope user, production Live prompt via gemini-2.5-flash; scored by code",
    questions: rows.length, errors: rows.filter((r) => r.error).length, review: rows.filter((r) => r.review).length,
    knowledgeUpdate: { correct: ku.filter((r) => r.answerCorrect).length, of: ku.length, answerInContext: ku.filter((r) => r.inContext).length },
    abstention: { correct: ab.filter((r) => r.answerCorrect).length, of: ab.length },
    lostTurns: rows.reduce((n, r) => n + (r.lostTurns ?? 0), 0), turns: rows.reduce((n, r) => n + (r.turns ?? 0), 0),
    geminiCalls: budget.used(),
  };
  writeFileSync(join(outDir, "results.json"), `${JSON.stringify({ summary, rows }, null, 2)}\n`);
  console.log(JSON.stringify(summary, null, 2));
}
process.exit(0);
