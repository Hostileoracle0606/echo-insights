/**
 * Builds the LM-130 alias set for one split (val or test) from existing benchmark worlds:
 *   npm run eval:alias:build -- --split val|test --data-root <dir with val/ and test/ worlds.jsonl>
 *     [--per-kind 2] [--worlds N] [--concurrency 2] [--reference <version dir>] [--skip-qa]
 *
 * Labels come from code (cases.mjs). One writer call per world writes every case's line
 * (Claude on the owner's plan, Codex for ~20% of worlds via writerFor); outputs are cached in
 * writer-cache.json, so a rerun or a resume after a plan limit costs nothing for finished worlds.
 * Speech noise is applied after the checks pass (R26). Then the QA run (ml/dataqa qa_run: Data
 * Designer validator column + Qwen judge on Ollama) writes qa.jsonl and disagreements.json; the
 * disagreements become owner review batches (proportionalSample); card.json and diversity.json
 * follow. Output: eval/alias/data/<split>/, versioned with archiveVersion.
 * Exit: 0 built; 1 QA judge unavailable or leakage; 3 stopped by a plan limit (rerun to resume).
 */
import { execFileSync, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import { PlanLimitReached, PlanUnavailable, assertPlanAuth, createPlanRunner } from "../lib/claude-plan.mjs";
import { createCodexRunner } from "../lib/codex-plan.mjs";
import { checkRoles, judgeFor, loadCalibration } from "../lib/roles.mjs";
import { heldOutItems, leakageReport, nameCollisions } from "../stages/gen/leakage.mjs";
import { NOISE_RATE } from "../stages/gen/noise.mjs";
import { proportionalSample, reviewPage } from "../stages/gen/review.mjs";
import { archiveVersion, versionId } from "../stages/gen/versions.mjs";
import { WRITER_MODELS, writerFor, writerShares } from "../stages/gen/write.mjs";
import { ALIAS_KINDS, aliasCases, applyAliasNoise, writeAliasWorld } from "./cases.mjs";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "../..");
const args = process.argv.slice(2);
const flag = (name: string) => { const i = args.indexOf(name); return i >= 0 ? args[i + 1] : undefined; };
const split = flag("--split") ?? "";
if (!["val", "test"].includes(split)) { console.error("alias build: --split must be val or test"); process.exit(2); }
const dataRoot = flag("--data-root");
if (!dataRoot) { console.error("alias build: --data-root <dir holding val/ and test/ worlds.jsonl> is required"); process.exit(2); }
const perKind = Number(flag("--per-kind") ?? 2);
const limit = flag("--worlds") ? Number(flag("--worlds")) : Infinity;
const concurrency = Number(flag("--concurrency") ?? 2);
const skipQa = args.includes("--skip-qa");
const judgeUrl = process.env.DATAQA_JUDGE_URL ?? "http://127.0.0.1:11434/v1";
const judgeModel = process.env.DATAQA_JUDGE_MODEL ?? "qwen2.5:1.5b";

const outRoot = join(root, "eval/alias/data");
const dir = join(outRoot, split);
mkdirSync(dir, { recursive: true });
const readJsonl = (p: string) => (existsSync(p) ? readFileSync(p, "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l)) : []);
const worldsPath = join(resolve(dataRoot), split, "worlds.jsonl");
if (!existsSync(worldsPath)) { console.error(`alias build: ${worldsPath} not found`); process.exit(2); }
const worlds = readJsonl(worldsPath).map((r) => r.world).sort((a, b) => a.seed - b.seed).slice(0, limit);

const cachePath = join(dir, "writer-cache.json");
const cacheData: Record<string, unknown> = existsSync(cachePath) ? JSON.parse(readFileSync(cachePath, "utf8")) : {};
const cache = { get: (k: string) => cacheData[k], set: (k: string, v: unknown) => { cacheData[k] = v; } };
const saveCache = () => writeFileSync(cachePath, `${JSON.stringify(cacheData)}\n`);
let calls = 0;
const counted = (runner: any) => ({ run: async (req: unknown) => { calls += 1; return runner.run(req); } });

await assertPlanAuth();
const codexModel = process.env.LUMEN_CODEX_WRITER_MODEL ?? WRITER_MODELS.openai;
const runners: Record<string, any> = {};
const runnerFor = (family: string) => (runners[family] ??= counted(family === "openai" ? (createCodexRunner as any)({ model: codexModel }) : createPlanRunner()));
const modelFor = (family: string) => (family === "openai" ? codexModel : WRITER_MODELS.anthropic);

const results = new Map<string, { rows: any[]; dropped: any[]; generated: any[] }>();
let stopped: string | null = null;
const todo = [...worlds];
async function worker() {
  while (todo.length && !stopped) {
    const world = todo.shift()!;
    const cases = aliasCases(world, { perKind });
    const family = writerFor(world.id, world.seed);
    try {
      const { written, dropped } = await writeAliasWorld({ world, cases, runner: runnerFor(family), cache, family });
      const noised = applyAliasNoise(cases, written, world.seed);
      const byId = new Map(cases.map((c) => [c.id, c]));
      const writer = { family, model: modelFor(family) };
      const rows = noised.map((r) => ({ ...byId.get(r.id), text: r.text, noised: Boolean(r.noised), writer, split, synthetic: true }));
      results.set(world.id, { rows, dropped, generated: cases });
      console.log(`alias ${world.id}: ${rows.length} cases (${rows.filter((r) => r.noised).length} noised, ${dropped.length} dropped), writer ${family}`);
    } catch (error) {
      if (error instanceof PlanLimitReached || error instanceof PlanUnavailable) { stopped = `${error.name}: ${error.message}`; break; }
      throw error;
    } finally {
      saveCache();
    }
  }
}
await Promise.all(Array.from({ length: concurrency }, worker));

if (stopped) {
  const done = results.size;
  writeFileSync(join(dir, "build-status.json"), `${JSON.stringify({ split, stoppedByPlanLimit: stopped, worldsDone: done, worldsTotal: worlds.length, writerCalls: calls, at: new Date().toISOString() }, null, 2)}\n`);
  console.log(`alias ${split}: stopped after ${done} of ${worlds.length} worlds (${stopped}); finished worlds are cached, rerun to resume`);
  process.exit(3);
}

const ordered = worlds.filter((w) => results.has(w.id)).map((w) => results.get(w.id)!);
const rows = ordered.flatMap((r) => r.rows);
const generated = ordered.flatMap((r) => r.generated);
const droppedCases = ordered.flatMap((r) => r.dropped);
const casesText = rows.map((r) => JSON.stringify(r)).join("\n") + (rows.length ? "\n" : "");

// Leakage: this split's lines vs the other alias split's; invented names vs held-out sets.
const items = (rs: any[]) => rs.map((r) => ({ id: r.id, kind: "turn", text: r.text }));
const otherSplit = split === "val" ? "test" : "val";
const crossLeakage = leakageReport(items(rows), items(readJsonl(join(outRoot, otherSplit, "cases.jsonl"))));
const heldOut = heldOutItems({ memoryScenariosDir: join(root, "eval/memory/scenarios"), anchorPath: join(root, "eval/anchor/anchor.jsonl") });
const heldOutLeakage = leakageReport(items(rows), heldOut);
const heldOutNames = nameCollisions(rows.map((r) => ({ id: r.id, names: r.candidates.map((c: { name: string }) => c.name) })), heldOut);

const archivedVersion = archiveVersion(dir, { main: "cases.jsonl" });
writeFileSync(join(dir, "cases.jsonl"), casesText);

// Judges: the QA judge column is Qwen (alibaba, second opinion); the role-correct primary judge per writer family is recorded.
const families = [...new Set(rows.map((r) => r.writer.family))].sort();
const calibration = loadCalibration(join(root, "eval/results/calibration.json"));
const roleChecks = families.map((f) => ({ writer: f, ...checkRoles({ writer: f, judge: judgeModel }) }));
if (roleChecks.some((c) => !c.ok)) { console.error(`alias build: role violation ${JSON.stringify(roleChecks)}`); process.exit(2); }
const judges = [
  { role: "qa", family: "alibaba", model: judgeModel, via: "NeMo Data Designer 1.1.0 judge column on Ollama", exploratory: true },
  ...families.map((f) => ({ role: "primary", writerFamily: f, kind: "alias", ...judgeFor({ writerFamily: f, kind: "alias", calibration }) })),
];

const count = (rs: any[], key: (r: any) => string) => rs.reduce((m: Record<string, number>, r) => { m[key(r)] = (m[key(r)] ?? 0) + 1; return m; }, {});
const generatorCommit = execFileSync("git", ["rev-parse", "--short", "HEAD"], { cwd: root }).toString().trim();
const manifest: Record<string, any> = {
  synthetic: true,
  split,
  smoke: Number.isFinite(limit),
  purpose: "eval",
  generatorCommit,
  source: { worlds: `${split}/worlds.jsonl`, worldsSha256: createHash("sha256").update(readFileSync(worldsPath)).digest("hex"), worldCount: worlds.length, note: "feat/reranker eval/stages/data (git archive)" },
  writer: "Claude (opus) via Claude Code headless and Codex via codex exec, both on the owner's plans; one call per world",
  seeds: { perWorld: "world.seed", perKind },
  counts: { worlds: ordered.length, cases: rows.length, byKind: count(rows, (r) => r.kind), byVariant: count(rows, (r) => `${r.kind}:${r.variant}`) },
  familyLoss: Object.fromEntries(ALIAS_KINDS.map((k) => [k, { generated: generated.filter((c) => c.kind === k).length, kept: rows.filter((r) => r.kind === k).length }])),
  droppedCases,
  leakage: crossLeakage.length ? crossLeakage : "clean",
  heldOutLeakage: heldOutLeakage.length ? heldOutLeakage : "clean",
  heldOutNameCollisions: heldOutNames.length ? heldOutNames : "clean",
  version: versionId(split, casesText),
  previousVersion: archivedVersion,
  writers: writerShares(rows),
  writerCalls: calls,
  judges,
  roleChecks,
  speechNoise: { rate: NOISE_RATE, noisedCases: rows.filter((r) => r.noised).length },
  promptSha256: createHash("sha256").update(readFileSync(join(root, "eval/alias/cases.mjs"))).digest("hex"),
  labelSources: ["code"],
  labelDepth: 0,
  inputDepth: 1,
  inputFromProductionPipeline: false,
  upstream: [],
};
const manifestPath = join(dir, "manifest.json");
const writeManifest = () => writeFileSync(manifestPath, `${JSON.stringify(manifest, null, 2)}\n`);
writeManifest();
const collisions = crossLeakage.length + heldOutLeakage.length + heldOutNames.length;
console.log(`alias ${split}: ${rows.length} cases from ${ordered.length} worlds, ${droppedCases.length} dropped, ${calls} writer calls, leakage ${collisions ? `${collisions} collisions` : "clean"}`);

const dataqa = join(root, "ml/dataqa");
const uv = (pyArgs: string[]) => spawnSync("uv", ["run", "python", "-m", ...pyArgs], { cwd: dataqa, encoding: "utf8", maxBuffer: 256 * 1024 * 1024, env: { ...process.env, DATAQA_JUDGE_MODEL: judgeModel } });
const lastJson = (out: string) => { const line = out.trim().split("\n").reverse().find((l) => l.startsWith("{")); return line ? JSON.parse(line) : null; };

if (!skipQa) {
  const qa = uv(["dataqa.qa_run", join(dir, "cases.jsonl"), "--judge-url", judgeUrl, "--judge-model", judgeModel]);
  if (qa.status !== 0) {
    manifest.qa = { status: "judge-unavailable", error: (qa.stderr ?? "").trim().split("\n").slice(-3).join(" ") };
    writeManifest();
    console.error(`alias ${split}: QA judge unavailable; no qa.jsonl written. ${manifest.qa.error}`);
    process.exit(1);
  }
  const summary = lastJson(qa.stdout);
  // Disagreements (judge 'disagree' or 'unclear') go to the owner's review queue in proportional batches.
  const dis = JSON.parse(readFileSync(join(dir, "disagreements.json"), "utf8"));
  const byId = new Map(rows.map((r) => [r.id, r]));
  const labelText = (r: any) => (r.expect === "new" ? "a new person" : r.expect === "ambiguous" ? `can't tell which ${r.short}` : r.candidates.find((c: any) => c.id === r.expect)?.name ?? r.expect);
  const records = dis.rows.map((d: any) => {
    const r = byId.get(d.id);
    return {
      world: { id: r.worldId, finalGraph: { entities: [] }, queries: [{ id: r.id, family: r.kind, intent: `code label: ${r.kind} → ${labelText(r)} (judge said ${d.verdict}: ${d.reason})`, answer: labelText(r), answerable: true, gold: [] }] },
      written: { turns: r.candidates.map((c: any) => ({ session: 0, text: `known person: ${c.name} (${c.profile})` })), queries: [{ id: r.id, text: r.text }] },
    };
  });
  const batches: string[] = [];
  const seen = new Set<string>();
  for (let index = 1; seen.size < records.length && index <= records.length; index += 1) {
    const sample = proportionalSample(records, { batch: 50, seed: 1, index }).filter((s) => !seen.has(s.queryId));
    if (!sample.length) continue;
    for (const s of sample) seen.add(s.queryId);
    const file = `review-sample-batch${index}.json`;
    writeFileSync(join(dir, file), `${JSON.stringify(sample, null, 2)}\n`);
    if (index === 1) writeFileSync(join(dir, "review.html"), reviewPage(sample));
    batches.push(file);
  }
  manifest.qa = { status: "done", judge: { family: "alibaba", model: judgeModel }, ...summary };
  manifest.reviewQueue = { source: "disagreements.json", items: records.length, batches, note: "disagreements are reviewed by the owner and regenerated, never edited" };
  writeManifest();
  console.log(`alias ${split}: QA ${summary.passed}/${summary.rows} passed, ${summary.disagreements} disagreements (${summary.disagree} disagree, ${summary.unclear} unclear) in ${batches.length} review batches`);
}

const card = uv(["dataqa.card", dir]);
console.log((card.stdout ?? "").trim());
const reference = flag("--reference") ?? dir; // the first alias version is its own reference
const previousDir = archivedVersion && archivedVersion !== manifest.version ? join(dir, "versions", archivedVersion) : null;
const div = uv(["dataqa.diversity", dir, "--reference", reference, ...(previousDir ? ["--previous", previousDir] : [])]);
console.log(`alias ${split}: diversity ${(div.stdout ?? "").trim().split("\n").pop()}${div.status ? ` (exit ${div.status}) ${(div.stderr ?? "").trim().split("\n").slice(-2).join(" ")}` : ""}`);
process.exit(collisions ? 1 : 0);
