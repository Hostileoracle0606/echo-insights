/**
 * Builds one benchmark split:
 *   npm run eval:stages:gen -- --split train|val|test --worlds N [--seed S] [--smoke] [--concurrency C]
 *
 * Worlds come from world.mjs (code-decided ground truth); Claude writes the
 * language on the owner's plan (write.mjs). Claude outputs are cached in the
 * split's writer-cache.json, so a rebuild costs nothing and is reproducible.
 * Resumable: existing worlds are kept; a plan usage limit stops cleanly.
 * Fails (exit 1) when any text collides with another split, a memory-eval scenario
 * or the human anchor set, or a world reuses a held-out full name (leakage.mjs).
 */
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import { PlanLimitReached, assertPlanAuth, createPlanRunner } from "../../lib/claude-plan.mjs";
import { createCodexRunner } from "../../lib/codex-plan.mjs";
import { familyLoss } from "./familyloss.mjs";
import { dedupe, heldOutItems, leakageByTemplate, leakageReport, nameCollisions } from "./leakage.mjs";
import { SPLITS } from "./names.mjs";
import { applyNoise } from "./noise.mjs";
import { WorldSchema } from "./schema.mjs";
import { makeWorld } from "./world.mjs";
import { archiveVersion, carriedReview, loadRegenerate, readManifest, regenerateWorlds, versionId } from "./versions.mjs";
import { WRITER_MODELS, WorldDropped, writeWorld, writerFor, writerShares } from "./write.mjs";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "../../..");
const args = process.argv.slice(2);
const flag = (name: string) => { const i = args.indexOf(name); return i >= 0 ? args[i + 1] : undefined; };
const split = flag("--split") ?? "";
if (!SPLITS.includes(split)) { console.error("build: --split must be train, val or test"); process.exit(2); }
const smoke = args.includes("--smoke");
const count = Number(flag("--worlds") ?? (smoke ? 3 : 0));
// Disjoint seed ranges per split: a world's history never repeats across splits.
const SEED_BASE: Record<string, number> = { train: 1, val: 10001, test: 20001 };
const start = Number(flag("--seed") ?? SEED_BASE[split]);
const concurrency = Number(flag("--concurrency") ?? 2);

const dataRoot = join(root, "eval/stages/data", smoke ? "smoke" : "");
const dir = join(dataRoot, split);
mkdirSync(dir, { recursive: true });
const worldsPath = join(dir, "worlds.jsonl");
const cachePath = join(dir, "writer-cache.json");
const readJsonl = (p: string) => (existsSync(p) ? readFileSync(p, "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l)) : []);

const cacheData: Record<string, unknown> = existsSync(cachePath) ? JSON.parse(readFileSync(cachePath, "utf8")) : {};
const cache = { get: (k: string) => cacheData[k], set: (k: string, v: unknown) => { cacheData[k] = v; } };
const saveCache = () => writeFileSync(cachePath, `${JSON.stringify(cacheData)}\n`);

const existing = new Map(readJsonl(worldsPath).map((w) => [w.world.id, w]));
// Worlds the owner marked wrong (regenerate.json) are written again with a salted cache key: new text for them only.
const regenerate = loadRegenerate(dir);
let regenWorlds: Map<string, number>;
try { regenWorlds = regenerateWorlds(regenerate, [...existing.values()]); } catch (e) { console.error(`build: ${(e as Error).message}`); process.exit(2); }
const regenSeeds = [...regenWorlds.keys()].map((id) => existing.get(id).world.seed);
for (const id of regenWorlds.keys()) existing.delete(id);
const dropped: Array<{ id: string; errors: string[] }> = [];
const droppedWorlds: any[] = [];
let stopped: string | null = null;

await assertPlanAuth();
// Two writer families: Claude for most worlds, Codex (on the ChatGPT plan) for about 20%.
// Same prompts, checks and regeneration for both; the assignment is seeded per world.
const codexModel = process.env.LUMEN_CODEX_WRITER_MODEL ?? WRITER_MODELS.openai;
const runners: Record<string, any> = { anthropic: createPlanRunner() };
const runnerFor = (family: string) => (runners[family] ??= (createCodexRunner as any)({ model: codexModel }));
const modelFor = (family: string) => (family === "openai" ? codexModel : WRITER_MODELS.anthropic);
const seeds = [...new Set([...Array.from({ length: count }, (_, i) => start + i), ...regenSeeds])].sort((a, b) => a - b);
const todo = seeds.map((seed) => makeWorld({ seed, split })).filter((w) => !existing.has(w.id));

async function worker() {
  while (todo.length && !stopped) {
    const world = todo.shift()!;
    const parsed = WorldSchema.safeParse(world);
    if (!parsed.success) { droppedWorlds.push(world); dropped.push({ id: world.id, errors: [`schema: ${parsed.error.issues[0]?.message}`] }); continue; }
    try {
      const family = writerFor(world.id, world.seed);
      // The cache keeps the writer's raw output; speech noise is applied after the checks passed and never cached.
      const round = regenWorlds.get(world.id);
      const raw = await writeWorld({ world, runner: runnerFor(family), cache, family, salt: round ? `regen:${round}` : "" });
      const written = { ...raw, turns: applyNoise(world, raw.turns, world.seed) };
      existing.set(world.id, { world, written, writer: { family, model: modelFor(family) } });
      console.log(`build ${world.id}: ${written.turns.length} turns (${written.turns.filter((t: { noised?: boolean }) => t.noised).length} noised), ${written.queries.length} questions, writer ${family}`);
    } catch (error) {
      if (error instanceof WorldDropped) { droppedWorlds.push(world); dropped.push({ id: world.id, errors: error.errors }); console.log(`build ${world.id}: dropped`); continue; }
      if (error instanceof PlanLimitReached) { stopped = error.message; break; }
      throw error;
    } finally {
      saveCache();
    }
  }
}
await Promise.all(Array.from({ length: concurrency }, worker));

// Within-split dedup of questions (keep the first of near-identical ones).
const records = [...existing.values()].sort((a, b) => a.world.seed - b.world.seed);
const queryItems = records.flatMap((r) => r.written.queries.map((q: { id: string; text: string }) => ({ id: q.id, kind: "query", text: q.text })));
const keptIds = new Set(dedupe(queryItems).map((q) => q.id));
const removedDuplicates = queryItems.filter((q) => !keptIds.has(q.id)).map((q) => q.id);

// Immutable versions: keep the previous build under versions/<id>/ before overwriting.
// The owner's review tally carries over only to a rebuild with the very same version id.
const oldManifest = readManifest(dir);
const archivedVersion = archiveVersion(dir);
const worldsText = records.map((r) => JSON.stringify(r)).join("\n") + (records.length ? "\n" : "");
writeFileSync(worldsPath, worldsText);

// Leakage against every other split already built (same data root).
const items = (recs: any[]) => recs.flatMap((r) => [
  ...r.written.turns.map((t: { session: number; text: string }, i: number) => ({ id: `${r.world.id}-t${i + 1}`, kind: "turn", text: t.text })),
  ...r.written.queries.map((q: { id: string; text: string }) => ({ id: q.id, kind: "query", text: q.text })),
]);
const others = SPLITS.filter((s) => s !== split).flatMap((s) => readJsonl(join(dataRoot, s, "worlds.jsonl")));
const leakage = leakageReport(items(records), items(others));


// Held-out sets: memory-eval scenarios and the human anchor set. Any shared wording
// (near-duplicate, 8-gram) or full-name collision fails the build.
const heldOut = heldOutItems({ memoryScenariosDir: join(root, "eval/memory/scenarios"), anchorPath: join(root, "eval/anchor/anchor.jsonl") });
const heldOutLeakage = leakageReport(items(records), heldOut);
const heldOutNames = nameCollisions(
  records.map((r) => ({ id: r.world.id, names: r.world.finalGraph.entities.flatMap((e: { name: string; aliases: string[] }) => [e.name, ...e.aliases]) })),
  heldOut,
);
const byTemplate = leakageByTemplate([...leakage, ...heldOutLeakage], records);
const collisions = leakage.length + heldOutLeakage.length + heldOutNames.length;

const generatorCommit = execFileSync("git", ["rev-parse", "--short", "HEAD"], { cwd: root }).toString().trim();
const manifest = {
  synthetic: true,
  split,
  smoke,
  generatorCommit,
  writer: "Claude (opus) via Claude Code headless and Codex via codex exec, both on the owner's plans; see writers for the per-world split",
  seeds: { start, requested: count },
  counts: {
    worlds: records.length,
    queries: queryItems.length - removedDuplicates.length,
    answerable: records.flatMap((r) => r.world.queries).filter((q: { id: string; answerable: boolean }) => q.answerable && keptIds.has(q.id)).length,
    byFamily: Object.fromEntries([...new Set(records.flatMap((r) => r.world.queries.map((q: { family: string }) => q.family)))].map((f) => [f,
      records.flatMap((r) => r.world.queries).filter((q: { id: string; family: string }) => q.family === f && keptIds.has(q.id)).length])),
  },
  droppedWorlds: dropped,
  removedDuplicateQueries: removedDuplicates,
  leakage: leakage.length ? leakage : "clean",
  heldOutLeakage: heldOutLeakage.length ? heldOutLeakage : "clean",
  heldOutNameCollisions: heldOutNames.length ? heldOutNames : "clean",
  leakageByTemplate: byTemplate,
  stoppedByPlanLimit: stopped,
  version: versionId(split, worldsText),
  previousVersion: archivedVersion,
  writers: writerShares(records),
  speechNoise: { rate: 0.3, noisedTurns: records.flatMap((r) => r.written.turns).filter((t: { noised?: boolean }) => t.noised).length },
  promptSha256: createHash("sha256").update(readFileSync(join(root, "eval/stages/gen/prompts.mjs"))).digest("hex"),
  labelDepth: 0,
  inputDepth: 1,
  inputFromProductionPipeline: false,
  upstream: [],
  purpose: "eval",
  // Per question family: queries generated (kept worlds plus dropped ones) vs kept after world drops and dedup; this build has no leakage removal.
  familyLoss: familyLoss(records, droppedWorlds, keptIds),
  ...(regenWorlds.size ? { regenerated: Object.fromEntries(regenWorlds) } : {}),
  ...carriedReview(oldManifest, versionId(split, worldsText)),
};
writeFileSync(join(dir, "manifest.json"), `${JSON.stringify(manifest, null, 2)}\n`);
console.log(`build ${split}: ${records.length} worlds, ${manifest.counts.queries} questions, ${dropped.length} dropped, leakage ${collisions ? `${collisions} collisions (${leakage.length} cross-split, ${heldOutLeakage.length} held-out text, ${heldOutNames.length} held-out names)` : "clean"}${stopped ? `; stopped by plan limit (${stopped})` : ""}`);
process.exit(collisions ? 1 : 0);
