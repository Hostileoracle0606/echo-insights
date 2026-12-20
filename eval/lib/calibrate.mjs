// Locked-rubric judge calibration against the human anchor set (G8).
//
// A judge's rubric is hashed: its system prompt and output schema, the code that
// builds its input and maps its verdict, the candidate builder (calibration-items.mjs)
// and the CALIBRATION_VERSION / rubric version constants, so any judge-side change
// is a new rubric. Every attempt is logged with its kind, rubric and the anchor rows
// it saw. Once a rubric has been tried for a kind (by ANY backend), a different
// rubric for that kind may only use anchor rows written after that attempt and never
// a row that attempt saw, so a rubric cannot be tuned on the rows that will grade it.
import { createHash } from 'node:crypto';
import { appendFileSync, existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';

import { loadAnchor } from '../anchor/schema.mjs';
import { calibrationItems, rowKindFor, usableFor } from './calibration-items.mjs';

/** Bump when calibrate()'s method changes (thresholds, item construction, scoring); it re-locks every rubric. */
export const CALIBRATION_VERSION = 2;
// The candidate builder and verdict adapters live in this file; its exact source joins every rubric hash.
const CANDIDATE_SOURCE = readFileSync(new URL('./calibration-items.mjs', import.meta.url), 'utf8');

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

const sources = (xs) => [].concat(xs ?? []).map((f) => (typeof f === 'function' ? f.toString() : String(f))).join('\n--\n');

/**
 * sha256 of everything on the judge's side of a verdict (schema key order does not matter): the system prompt,
 * the output schema, `template` (the functions that build the judge's input), `verdict` (the functions that map
 * its output to correct/wrong), `version` (the judge's own RUBRIC_VERSION), CALIBRATION_VERSION and the source of
 * calibration-items.mjs (the candidate builder). Changing any of them changes the hash: the lock (R4) and
 * recalibration (R17) follow.
 */
export function rubricHash(systemPrompt, schema, { template = [], verdict = [], version = null } = {}) {
  return createHash('sha256').update([
    `calibration-version ${CALIBRATION_VERSION}`, `rubric-version ${version}`, systemPrompt, canon(schema),
    '--template--', sources(template), '--verdict--', sources(verdict), '--candidates--', CANDIDATE_SOURCE,
  ].join('\n')).digest('hex');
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

/** Latest entry by `at` for (backend, model, kind), or undefined; with no model, any model of the backend. */
export function latestEntry(entries, backend, kind, model) {
  return (entries ?? []).filter((e) => e.backend === backend && e.kind === kind && (model === undefined || e.model === model))
    .sort((x, y) => String(y.at).localeCompare(String(x.at)))[0];
}

/**
 * Anchor rows a rubric may be calibrated on (R4, scoped per kind across backends): rows of the judged kind
 * written after the most recent logged attempt for this kind whose rubric differs, by any backend, and not
 * among the rows (`rowIds`) any such attempt saw. With no such attempt, every row of the kind.
 * `backend` is accepted for callers but no longer narrows the lock.
 */
export function eligibleRows({ anchorRows, log, kind, rubric }) {
  const rowKind = rowKindFor(kind);
  const others = (log ?? []).filter((e) => e.kind === kind && e.rubric !== rubric);
  const cutoff = others.map((e) => Date.parse(e.at)).reduce((m, t) => Math.max(m, t), -Infinity);
  const seen = new Set(others.flatMap((e) => e.rowIds ?? []));
  return (anchorRows ?? []).filter((r) => r?.kind === rowKind && Date.parse(r.writtenAt) > cutoff && !seen.has(r.id));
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
 * R17: when the latest logged attempt for (backend, model, kind) has the same
 * rubric and anchorHash, that entry is returned as is: no judge calls, nothing
 * pushed. R18: rows `usableFor(kind)` rejects are counted in `skipped`, not n.
 */
export async function calibrate({ runner, anchorRows, kind, rubric, judgeOne, log = [], now = null, seed = 1 }) {
  const at = now ?? new Date().toISOString();
  const eligible = eligibleRows({ anchorRows, log, backend: runner.backend, kind, rubric });
  const hash = anchorHash(eligible);
  const previous = latestEntry(log, runner.backend, kind, runner.model);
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
    rowIds: eligible.map((r) => r.id),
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
