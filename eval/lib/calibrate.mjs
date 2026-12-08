// Locked-rubric judge calibration against the human anchor set (G8).
//
// A judge's rubric (system prompt + output schema) is hashed. Every attempt is
// logged per (backend, kind). Once a rubric has been tried, a different rubric
// for the same backend and kind may only use anchor rows written after that
// attempt, so a rubric cannot be tuned on the rows that will grade it.
import { createHash } from 'node:crypto';
import { appendFileSync, existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';

import { loadAnchor } from '../anchor/schema.mjs';
import { calibrationItems, rowKindFor, usableFor } from './calibration-items.mjs';

export const MIN_N = 60;
export const MIN_KAPPA = 0.7;
export const MIN_LOWER = 0.5;
export const MIN_CONSISTENCY = 0.95;
const VERDICTS = new Set(['correct', 'wrong']);

function canon(v) {
  if (Array.isArray(v)) return `[${v.map(canon).join(',')}]`;
  if (v && typeof v === 'object') return `{${Object.keys(v).sort().map((k) => `${JSON.stringify(k)}:${canon(v[k])}`).join(',')}}`;
  return JSON.stringify(v);
}

/** sha256 of the judge's system prompt and its output schema (key order does not matter). */
export function rubricHash(systemPrompt, schema) {
  return createHash('sha256').update(`${systemPrompt}\n${canon(schema)}`).digest('hex');
}

export function mulberry32(seed) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

/** Cohen's kappa over [raterA, raterB] pairs. */
export function cohensKappa(pairs) {
  if (!pairs.length) return null;
  const n = pairs.length;
  const a = new Map();
  const b = new Map();
  let agree = 0;
  for (const [x, y] of pairs) {
    if (x === y) agree += 1;
    a.set(x, (a.get(x) ?? 0) + 1);
    b.set(y, (b.get(y) ?? 0) + 1);
  }
  const po = agree / n;
  let pe = 0;
  for (const [k, ca] of a) pe += (ca / n) * ((b.get(k) ?? 0) / n);
  if (pe >= 1) return po === 1 ? 1 : 0;
  return (po - pe) / (1 - pe);
}

/**
 * Percentile bootstrap 95% interval for kappa. With `groups` (one key per
 * pair) whole groups are resampled, so pairs from one anchor row move together.
 */
export function kappaInterval(pairs, { resamples = 1000, seed = 1, groups } = {}) {
  if (!pairs.length) return { lower: null, upper: null };
  const rnd = mulberry32(seed);
  const clusters = [];
  if (groups) {
    const by = new Map();
    pairs.forEach((p, i) => { const k = groups[i]; if (!by.has(k)) by.set(k, []); by.get(k).push(p); });
    clusters.push(...by.values());
  } else clusters.push(...pairs.map((p) => [p]));
  const stats = [];
  for (let r = 0; r < resamples; r += 1) {
    const sample = [];
    for (let i = 0; i < clusters.length; i += 1) sample.push(...clusters[Math.floor(rnd() * clusters.length)]);
    stats.push(cohensKappa(sample));
  }
  stats.sort((x, y) => x - y);
  const q = (p) => stats[Math.min(stats.length - 1, Math.max(0, Math.round(p * (stats.length - 1))))];
  return { lower: q(0.025), upper: q(0.975) };
}

/** Share of positions where the two runs gave the same verdict. */
export function consistency(a, b) {
  if (!a.length) return null;
  let same = 0;
  for (let i = 0; i < a.length; i += 1) if (a[i] === b[i]) same += 1;
  return same / a.length;
}

/** Latest entry by `at` for (backend, kind), or undefined. */
export function latestEntry(entries, backend, kind) {
  return (entries ?? []).filter((e) => e.backend === backend && e.kind === kind)
    .sort((x, y) => String(y.at).localeCompare(String(x.at)))[0];
}

/**
 * Anchor rows a rubric may be calibrated on (R4): rows of the judged kind
 * written after the most recent logged attempt, for this backend and kind,
 * whose rubric differs. With no such attempt, every row of the kind.
 */
export function eligibleRows({ anchorRows, log, backend, kind, rubric }) {
  const rowKind = rowKindFor(kind);
  const cutoff = (log ?? [])
    .filter((e) => e.backend === backend && e.kind === kind && e.rubric !== rubric)
    .map((e) => Date.parse(e.at))
    .reduce((m, t) => Math.max(m, t), -Infinity);
  return (anchorRows ?? []).filter((r) => r?.kind === rowKind && Date.parse(r.writtenAt) > cutoff);
}

/** sha256 of the eligible rows' canonical JSON, independent of file order (R17). */
export function anchorHash(rows) {
  const lines = rows.map(canon).sort();
  return createHash('sha256').update(lines.join('\n')).digest('hex');
}

function shuffled(xs, seed) {
  const rnd = mulberry32(seed);
  const out = [...xs];
  for (let i = out.length - 1; i > 0; i -= 1) {
    const j = Math.floor(rnd() * (i + 1));
    [out[i], out[j]] = [out[j], out[i]];
  }
  return out;
}

async function verdictOf(judgeOne, item, ctx) {
  const v = await judgeOne(item, ctx);
  if (!VERDICTS.has(v)) throw new Error(`calibration judge returned "${v}" for ${item.id}; expected correct or wrong`);
  return v;
}

/**
 * Calibrates one judge function (`judgeOne(item) -> 'correct'|'wrong'`) for
 * `kind` on the eligible anchor rows. Each row gives an agreeing and a
 * contradicting candidate; each candidate is judged twice, the second pass in
 * a rotated order so it sits in a different batch position. The attempt is
 * pushed onto `log` (an array of earlier attempts) and returned.
 *
 * R17: when the latest logged attempt for (backend, kind) has the same model,
 * rubric and anchorHash, that entry is returned as is: no judge calls, nothing
 * pushed. R18: rows `usableFor(kind)` rejects are counted in `skipped`, not n.
 */
export async function calibrate({ runner, anchorRows, kind, rubric, judgeOne, log = [], now = null, seed = 1 }) {
  const at = now ?? new Date().toISOString();
  const eligible = eligibleRows({ anchorRows, log, backend: runner.backend, kind, rubric });
  const hash = anchorHash(eligible);
  const previous = latestEntry(log, runner.backend, kind);
  if (previous && previous.model === runner.model && previous.rubric === rubric && previous.anchorHash === hash) return previous;
  const usable = eligible.filter((r) => usableFor(kind, r));
  const items = usable.flatMap((r) => calibrationItems(r));
  const order = shuffled(items, seed);
  const shift = Math.floor(order.length / 2);
  const second = order.map((_, i) => order[(i + shift) % order.length]);
  const first = new Map();
  const again = new Map();
  for (const [i, item] of order.entries()) first.set(item.id, await verdictOf(judgeOne, item, { pass: 1, position: i }));
  for (const [i, item] of second.entries()) again.set(item.id, await verdictOf(judgeOne, item, { pass: 2, position: i }));

  const pairs = [];
  const groups = [];
  for (const item of items) {
    for (const v of [first.get(item.id), again.get(item.id)]) { pairs.push([item.expect, v]); groups.push(item.rowId); }
  }
  const kappa = cohensKappa(pairs);
  const { lower, upper } = kappaInterval(pairs, { resamples: 1000, seed: 1, groups });
  const all = pairs.map((p) => p[1]);
  const entry = {
    backend: runner.backend, model: runner.model, kind, rubric,
    kappa, lower, upper,
    rawAgreement: pairs.length ? pairs.filter(([x, y]) => x === y).length / pairs.length : null,
    consistency: consistency(items.map((i) => first.get(i.id)), items.map((i) => again.get(i.id))),
    shareCorrect: all.length ? all.filter((v) => v === 'correct').length / all.length : null,
    n: usable.length,
    skipped: eligible.length - usable.length,
    anchorHash: hash,
    calibrated: false,
    at,
  };
  entry.calibrated = entry.n >= MIN_N && entry.kappa >= MIN_KAPPA && entry.lower >= MIN_LOWER && entry.consistency >= MIN_CONSISTENCY;
  log.push(entry);
  return entry;
}

export function readJsonl(path) {
  if (!existsSync(path)) return [];
  return readFileSync(path, 'utf8').split('\n').filter((l) => l.trim()).map((l) => JSON.parse(l));
}

/**
 * Runner entry point: loads the anchor set (missing = empty), reads
 * calibration-log.jsonl, calibrates, appends the attempt to the log and to
 * calibration.json in `resultsDir`. A reused entry (R17) writes nothing.
 * n=0 is a normal outcome: the judge stays exploratory and the run carries on.
 */
export async function runCalibration({ anchorPath, resultsDir, runner, kind, rubric, judgeOne, now = null }) {
  const anchorRows = existsSync(anchorPath) ? loadAnchor(anchorPath) : [];
  const logPath = join(resultsDir, 'calibration-log.jsonl');
  const calPath = join(resultsDir, 'calibration.json');
  const log = readJsonl(logPath);
  const before = log.length;
  const entry = await calibrate({ runner, anchorRows, kind, rubric, judgeOne, log, now });
  if (log.length === before) return entry;
  mkdirSync(dirname(logPath), { recursive: true });
  appendFileSync(logPath, `${JSON.stringify(entry)}\n`);
  const all = existsSync(calPath) ? JSON.parse(readFileSync(calPath, 'utf8')) : [];
  all.push(entry);
  writeFileSync(calPath, `${JSON.stringify(all, null, 2)}\n`);
  return entry;
}
