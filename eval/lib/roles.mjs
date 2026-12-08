// Role separation: the model that writes a row's data, the model that judges it
// and the system under test come from different families. The judge is chosen
// per row from the writer's family; a judge with no calibrated entry for the
// kind still runs but everything it judges is labelled `exploratory`.
import { existsSync, readFileSync } from 'node:fs';

import { createPlanRunner as realPlan } from './claude-plan.mjs';
import { createCodexRunner as realCodex } from './codex-plan.mjs';

export const FAMILIES = ['anthropic', 'openai', 'google', 'alibaba', 'human', 'code'];
const RULES = [
  [/^(opus|sonnet|haiku|fable|claude)/i, 'anthropic'],
  [/^(gpt|o\d|codex)/i, 'openai'],
  [/^(gemini|gemma)/i, 'google'],
  [/^qwen/i, 'alibaba'],
];
const JUDGE_OF = { anthropic: { backend: 'codex', model: 'gpt-6-luna' }, openai: { backend: 'claude', model: 'opus' } };
/** The model a backend will actually call; role checks and runners both use this. */
export function effectiveModel(backend, env = process.env, model) {
  if (backend === 'codex') return env.JUDGE_MODEL ?? model ?? JUDGE_OF.anthropic.model;
  return model ?? JUDGE_OF.openai.model;
}
const BACKEND_FAMILY = { codex: 'openai', claude: 'anthropic' };

export function familyOf(model) {
  for (const [re, family] of RULES) if (re.test(String(model))) return family;
  throw new Error(`unknown model family for "${model}"`);
}
const asFamily = (x) => (FAMILIES.includes(x) ? x : familyOf(x));

/** Latest calibration entry by `at` for (backend, kind), or undefined. */
function latest(calibration, backend, kind) {
  return (calibration ?? []).filter((e) => e.backend === backend && e.kind === kind)
    .sort((a, b) => String(b.at).localeCompare(String(a.at)))[0];
}

// `subjects` is accepted for symmetry; checkRoles enforces the subject rule.
export function judgeFor({ writerFamily, kind, calibration = [], env = process.env }) {
  const judge = JUDGE_OF[writerFamily];
  if (!judge) throw new Error(`no judge for writer family ${writerFamily}`);
  const entry = latest(calibration, judge.backend, kind);
  return { ...judge, model: effectiveModel(judge.backend, env), exploratory: entry?.calibrated !== true };
}

export function checkRoles({ writer, judge, subjects = [], env = process.env }) {
  const w = asFamily(writer);
  const j = asFamily(judge);
  const violations = [];
  if (j === w) violations.push(`judge family ${j} equals writer family`);
  for (const s of new Set(subjects.map(asFamily))) if (s === j) violations.push(`judge family ${j} equals subject family`);
  if (!violations.length) return { ok: true, violations, override: null };
  const reason = env.ALLOW_SAME_FAMILY_JUDGE_REASON?.trim();
  if (env.ALLOW_SAME_FAMILY_JUDGE === '1' && reason) return { ok: true, violations, override: { reason } };
  if (env.ALLOW_SAME_FAMILY_JUDGE === '1') violations.push('ALLOW_SAME_FAMILY_JUDGE needs ALLOW_SAME_FAMILY_JUDGE_REASON');
  return { ok: false, violations, override: null };
}

/** A runner for one backend only; a failure propagates and never falls back to the other. */
export function runnerFor({ backend, env = process.env, createCodexRunner = realCodex, createPlanRunner = realPlan, ...options }) {
  if (backend === 'codex') {
    const model = effectiveModel('codex', env, options.model);
    return { ...createCodexRunner({ ...options, model, env }), backend, model };
  }
  if (backend === 'claude') {
    const model = effectiveModel('claude', env, options.model);
    return { ...createPlanRunner({ ...options, model, env }), backend, model };
  }
  throw new Error(`judge backend must be claude or codex, not ${backend}`);
}

/**
 * Per writer family: the share correct among rows, with the judge(s) that
 * graded it. Slices are never pooled; each carries its own judges.
 */
export function bySlice(rows) {
  const out = {};
  for (const r of rows) {
    const s = (out[r.writerFamily] ??= { n: 0, hits: 0, judges: new Set(), exploratory: false });
    s.n += 1;
    if (r.correct) s.hits += 1;
    if (r.judge) s.judges.add(r.judge);
    if (r.exploratory) s.exploratory = true;
  }
  return Object.fromEntries(Object.entries(out).map(([f, s]) => [f, {
    n: s.n, correct: s.n ? s.hits / s.n : null, judges: [...s.judges].sort(), exploratory: s.exploratory,
  }]));
}

/** { backend: shareCorrect } from each backend's latest calibration entry (shared anchor items). */
export function leniency(calibration = []) {
  const out = {};
  for (const e of [...calibration].sort((a, b) => String(a.at).localeCompare(String(b.at)))) {
    if (typeof e.shareCorrect === 'number') out[e.backend] = e.shareCorrect;
  }
  return out;
}

/** eval/results/calibration.json (R3): an array of entries; a missing file means no calibration. */
export function loadCalibration(path) {
  return existsSync(path) ? JSON.parse(readFileSync(path, 'utf8')) : [];
}

export const SUBJECT_MODELS = ['gemini-2.5-flash'];

/**
 * One runner per writer family, each checked before any judge call. Returns
 * { byFamily: { family: { runner, judge, check } }, violations } so the caller exits 2 on a violation.
 */
export function planRoles({ writerFamilies, kind, subjects = SUBJECT_MODELS, calibration, env = process.env, factories = {} }) {
  const byFamily = {};
  const violations = [];
  for (const family of writerFamilies) {
    const judge = judgeFor({ writerFamily: family, kind, subjects, calibration, env });
    const check = checkRoles({ writer: family, judge: judge.model, subjects, env });
    if (!check.ok) violations.push(...check.violations.map((v) => `${family}: ${v}`));
    byFamily[family] = { judge, check, runner: check.ok ? runnerFor({ backend: judge.backend, env, model: judge.model, ...factories }) : null };
  }
  const judges = [...new Set(Object.values(byFamily).map((x) => x.judge.backend))];
  const overrides = Object.values(byFamily).map((x) => x.check.override).filter(Boolean);
  return {
    byFamily, violations,
    roles: {
      writers: writerFamilies, judges, subjects,
      override: overrides[0] ?? null,
      exploratory: Object.values(byFamily).some((x) => x.judge.exploratory),
      leniency: leniency(calibration),
    },
  };
}

/** One printable line for a report: who judged, whether it is exploratory, and any same-family override reason. */
export function rolesLine(roles) {
  const parts = [`writers ${roles.writers.join(', ')}`, `judges ${roles.judges.join(', ')}`, `subjects ${roles.subjects.join(', ')}`];
  if (roles.exploratory) parts.push('judged numbers are exploratory (judge not calibrated)');
  if (roles.override) parts.push(`SAME-FAMILY JUDGE OVERRIDE: ${roles.override.reason}`);
  return `roles: ${parts.join(' · ')}`;
}
