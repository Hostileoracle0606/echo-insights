// Canary splits for `npm run data:check`: a clean fixture that passes, and one fixture per failure
// (the clean fixture plus exactly ONE corruption), each with expect.json { exit, reason }.
//   node eval/canary/build-canaries.mjs            # rebuilds eval/canary/fixtures from the smoke split
// Fixtures are synthetic (the smoke split's invented names plus a stub review, judge and calibration).
import { cpSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const root = resolve(here, '../..');
export const SMOKE_DIR = join(root, 'eval/stages/data/smoke/test');
export const FIXTURES_DIR = join(here, 'fixtures');

// A name from eval/memory/scenarios (held-out). The anchor set is a held-out source too, but its file may be empty.
const HELD_OUT_NAME = 'Priyanka Rao';

const clone = (x) => JSON.parse(JSON.stringify(x));
const readJsonl = (p) => readFileSync(p, 'utf8').split('\n').filter((l) => l.trim()).map((l) => JSON.parse(l));
const writeJsonl = (p, rows) => writeFileSync(p, `${rows.map((r) => JSON.stringify(r)).join('\n')}\n`);
const writeJson = (p, x) => writeFileSync(p, `${JSON.stringify(x, null, 2)}\n`);

/** Seeded PRNG so every rebuild is byte-identical. */
function rng(seed) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

// The clean fixture is the smoke split itself (3 worlds, 20 turns, 10 questions: enough rows for the drift
// statistics to run). It used to replicate them 8 times under seeded renames, but renamed copies are
// near-duplicates of each other (88% of turns), which the deterministic duplicate check rightly fails, so a
// clean fixture must not be built that way. replicate() is kept for COPIES > 1 experiments.
const COPIES = 1;
const FIRST = ['Ansel', 'Brisa', 'Corwin', 'Delphine', 'Emeric', 'Farrah', 'Gideon', 'Halina', 'Idris', 'Jorunn', 'Kestrel', 'Lowell', 'Maren', 'Nikolai', 'Odalys', 'Pascoe', 'Quill', 'Rosalind', 'Soren', 'Tamsin', 'Ulric', 'Verity', 'Wystan', 'Xanthe'];
const LAST = ['Ashgrove', 'Blackwell', 'Carraway', 'Dunmore', 'Everhart', 'Fenwick', 'Galloway', 'Hartigan', 'Ingram', 'Jessop', 'Kettering', 'Lockhart', 'Merriweather', 'Northcott', 'Oakhurst', 'Pemberton', 'Quarrington', 'Redfern', 'Strathmore', 'Thackeray', 'Underhill', 'Vanterpool', 'Wetherby', 'Yarrow'];
const slug = (n) => n.toLowerCase().replace(/[^a-z0-9]+/g, '-');

/** Copy k (k >= 1) of a world: new id and seed, every person renamed from the pools. Copy 0 is the original. */
function replicate(record, k, index) {
  if (k === 0) return clone(record);
  const oldId = record.world.id;
  const newSeed = record.world.seed + 3 * k;
  const swaps = [[oldId, `${record.world.split}-${newSeed}`]];
  record.world.finalGraph.entities.filter((e) => e.type === 'person').forEach((e, j) => {
    const first = FIRST[(7 * k + 3 * index + 5 * j) % FIRST.length];
    const last = LAST[(11 * k + 5 * index + 3 * j + 1) % LAST.length];
    const [f0, l0] = e.nameParts ?? e.name.split(' ');
    swaps.push([e.name, `${first} ${last}`], [slug(e.name), slug(`${first} ${last}`)], [f0, first], [l0, last]);
  });
  let text = JSON.stringify(record);
  for (const [from, to] of swaps) text = text.replace(new RegExp(`\\b${from.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}\\b`, 'g'), to);
  const out = JSON.parse(text);
  out.world.seed = newSeed;
  return out;
}

/** Everything a passing split needs, on top of the smoke manifest. */
function cleanManifest(smoke, worlds) {
  const answerable = worlds.reduce((n, w) => n + w.world.queries.filter((q) => q.answerable).length, 0);
  const byFamily = {};
  for (const w of worlds) for (const q of w.world.queries) byFamily[q.family] = (byFamily[q.family] ?? 0) + 1;
  const total = Object.values(byFamily).reduce((a, b) => a + b, 0);
  // Stub owner review: 100 reviewed, 0 wrong, proportional to kept counts (Wilson upper95 0.037 < 0.05).
  const perFamily = Object.fromEntries(Object.entries(byFamily).map(([f, n]) => [f, { ok: Math.round((100 * n) / total), wrong: 0, unreviewed: 0, of: Math.round((100 * n) / total) }]));
  return {
    ...smoke,
    smoke: false,
    seeds: { start: smoke.seeds.start, requested: worlds.length },
    counts: { worlds: worlds.length, queries: total, answerable, byFamily },
    version: 'canary-1',
    writers: [{ family: 'anthropic', model: 'opus', share: 1 }],
    judges: [{ role: 'primary', writerFamily: 'anthropic', kind: 'stage', backend: 'codex', model: 'gpt-6-luna' }],
    promptSha256: 'c0ffee'.repeat(10) + 'c0ff',
    labelDepth: 1,
    inputDepth: 1,
    inputFromProductionPipeline: false,
    labelSources: ['model'],
    evaluatedOn: 'model',
    purpose: 'eval',
    upstream: [],
    familyLoss: Object.fromEntries(Object.entries(byFamily).map(([f, n]) => [f, { generated: n, kept: n }])),
    review: { perFamily, wrongIds: [] },
  };
}

// Calibration is matched by (backend, model, kind): the stub names the model the clean manifest records.
const CALIBRATION = [{ backend: 'codex', model: 'gpt-6-luna', kind: 'stage', calibrated: true, at: '2026-12-01T00:00:00Z', note: 'canary stub' }];

function allTurns(worlds) {
  return worlds.flatMap((w, wi) => (w.written?.turns ?? []).map((t, ti) => ({ wi, ti, t })));
}

const CORRUPTIONS = {
  'duplicate-turns': {
    // Caught by data:check's deterministic within-split duplicate check (> 5% of turns), with no previous report.
    expect: { exit: 1, reason: 'duplicates: fail — duplicate turns' },
    apply({ worlds }) {
      // 30% of all turns are overwritten with copies of one turn (the same text, repeated across worlds).
      const rnd = rng(12);
      const turns = allTurns(worlds);
      const pool = turns.slice(0, 1).map((x) => x.t.text);
      const picked = new Set();
      while (picked.size < Math.round(0.3 * turns.length)) picked.add(Math.floor(rnd() * turns.length));
      for (const i of [...picked].sort((a, b) => a - b)) {
        const { wi, ti } = turns[i];
        worlds[wi].written.turns[ti].text = pool[Math.floor(rnd() * pool.length)];
      }
    },
  },
  'wrong-label': {
    expect: { exit: 1, reason: 'label error' },
    apply({ worlds, manifest }) {
      const q = worlds[0].world.queries.find((x) => x.gold?.length);
      const other = worlds[0].world.finalGraph.entities.find((e) => e.id !== q.gold[0].entityId);
      q.gold[0].entityId = other.id; // the gold entity no longer matches the answer
      q.answer = other.name;
      manifest.review.perFamily[q.family].ok -= 9;
      manifest.review.perFamily[q.family].wrong = 9; // the owner's tally records it (9 of 100 > 5%)
      manifest.review.wrongIds = [q.id];
    },
  },
  'leaked-anchor-name': {
    expect: { exit: 1, reason: 'name collision' },
    apply({ worlds }) {
      const from = 'Benedikt Dunstan';
      const swap = (x) => (typeof x === 'string' ? x.replaceAll(from, HELD_OUT_NAME).replaceAll('Benedikt', 'Priyanka').replaceAll('Dunstan', 'Rao')
        : Array.isArray(x) ? x.map(swap) : x && typeof x === 'object' ? Object.fromEntries(Object.entries(x).map(([k, v]) => [k, swap(v)])) : x);
      worlds[0] = swap(worlds[0]);
    },
  },
  'same-family-judge': {
    expect: { exit: 1, reason: 'judge family anthropic equals writer family' },
    apply({ manifest }) {
      manifest.judges = [{ role: 'primary', writerFamily: 'anthropic', kind: 'stage', backend: 'claude', model: 'opus' }];
    },
  },
  'missing-lineage': {
    expect: { exit: 1, reason: 'unknown lineage' },
    apply({ manifest }) { delete manifest.writers; },
  },
  'family-skew': {
    expect: { exit: 1, reason: 'family loss skew' },
    apply({ manifest }) {
      const f = manifest.familyLoss.distractor;
      f.generated = Math.round(f.kept / 0.3); // 70% of this family's questions were dropped
    },
  },
  unreviewed: {
    expect: { exit: 1, reason: 'unreviewed' },
    apply({ manifest }) { delete manifest.review; },
  },
  'model-made-labels': {
    expect: { exit: 1, reason: 'training labels must be depth 0' },
    apply({ manifest }) {
      manifest.purpose = 'training';
      manifest.labelDepth = 1;
      manifest.labelSources = ['model'];
      manifest.evaluatedOn = 'model';
    },
  },
};

/** Builds `clean` from the smoke split at cleanDir, then every canary from it; returns the fixture names. */
export function buildCanaries(cleanDir, outDir) {
  const smoke = JSON.parse(readFileSync(join(cleanDir, 'manifest.json'), 'utf8'));
  const source = readJsonl(join(cleanDir, 'worlds.jsonl'));
  const base = Array.from({ length: COPIES }, (_, k) => source.map((r, i) => replicate(r, k, i))).flat();
  const manifest = cleanManifest(smoke, base);
  const write = (name, m, worlds, expect) => {
    const d = join(outDir, name);
    rmSync(d, { recursive: true, force: true });
    mkdirSync(d, { recursive: true });
    writeJson(join(d, 'manifest.json'), m);
    writeJsonl(join(d, 'worlds.jsonl'), worlds);
    writeJson(join(d, 'calibration.json'), CALIBRATION);
    writeJson(join(d, 'expect.json'), expect);
  };
  mkdirSync(outDir, { recursive: true });
  write('clean', manifest, base, { exit: 0, reason: '' });
  for (const [name, c] of Object.entries(CORRUPTIONS)) {
    const ctx = { manifest: clone(manifest), worlds: clone(base) };
    c.apply(ctx);
    write(name, ctx.manifest, ctx.worlds, c.expect);
  }
  return ['clean', ...Object.keys(CORRUPTIONS)];
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  if (!existsSync(SMOKE_DIR)) { console.error(`smoke split not found at ${SMOKE_DIR}`); process.exit(2); }
  console.log(buildCanaries(SMOKE_DIR, FIXTURES_DIR).join('\n'));
}
