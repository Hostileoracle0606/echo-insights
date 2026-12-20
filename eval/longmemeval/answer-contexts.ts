/**
 * Answers and scores other memory systems' saved search results with Lumen's own answer step and scorer:
 *   npx vite-node --config eval/memory/vite.config.ts eval/longmemeval/answer-contexts.ts -- --data <oracle.json> --contexts <contexts.json> --out <file>
 * contexts.json: { system: { questionId: contextText | toolReply } }: text from ml/memory-compare/compare.py, or the
 * iOS app's exact memory-tool reply (an object) from test/eval/ios_longmemeval_test.dart. Gemini (production
 * Live prompt) makes its memory call and gets that system's text back, as in Lumen's run (answer.ts).
 */
import { readFileSync, writeFileSync } from "node:fs";
import { createBudget, providerFetch } from "../memory/budget.mjs";
import { answerWithTool } from "./answer";
import { scoreItem, selectSlice } from "./slice.mjs";

const args = process.argv.slice(2);
const flag = (n: string) => { const i = args.indexOf(n); return i >= 0 ? args[i + 1] : undefined; };
const geminiKey = process.env.GEMINI_API_KEY!.trim();
const fetchImpl = providerFetch({ budget: createBudget(200), providerHosts: ["generativelanguage.googleapis.com"], minIntervalMs: 300 });
const slice = selectSlice(JSON.parse(readFileSync(flag("--data")!, "utf8")));
const contexts = JSON.parse(readFileSync(flag("--contexts")!, "utf8"));
const out: Record<string, any> = {};

for (const [system, byId] of Object.entries<Record<string, string | Record<string, unknown>>>(contexts)) {
  if (system.endsWith("-trace")) continue;
  const rows: any[] = [];
  for (const item of slice) {
    const stored = byId[item.question_id] ?? "";
    const toolReply = typeof stored === "string" ? { context: stored, quotes: [] } : stored;
    try {
      const reply = await answerWithTool({ question: item.question, retrieve: async () => toolReply, geminiKey, fetchImpl });
      const context = reply.context;
      const v = scoreItem({ ...item, abstain: item.question_id.endsWith("_abs"), answer: String(item.answer) }, { context, answer: reply.text });
      rows.push({ ...v, gold: String(item.answer), lumenAnswer: reply.text, contextChars: context.length });
    } catch (e) {
      rows.push({ questionId: item.question_id, error: (e as Error).message });
    }
  }
  const scored = rows.filter((r) => !r.error && !r.review);
  const ku = scored.filter((r) => !r.abstain);
  const ab = scored.filter((r) => r.abstain);
  out[system] = {
    summary: { knowledgeUpdate: { correct: ku.filter((r) => r.answerCorrect).length, of: ku.length, answerInContext: ku.filter((r) => r.inContext).length },
      abstention: { correct: ab.filter((r) => r.answerCorrect).length, of: ab.length }, errors: rows.filter((r) => r.error).length },
    rows,
  };
  console.log(system, JSON.stringify(out[system].summary));
}
writeFileSync(flag("--out")!, `${JSON.stringify(out, null, 2)}\n`);
process.exit(0);
