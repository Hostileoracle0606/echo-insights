import assert from 'node:assert/strict';
import test from 'node:test';

import { bySlice, checkRoles, familyOf, judgeFor, leniency, runnerFor } from './roles.mjs';

const entry = (o) => ({ backend: 'codex', model: 'gpt-6-luna', kind: 'stage', rubric: 'v1', kappa: 0.8, lower: 0.7, upper: 0.9, rawAgreement: 0.9, consistency: 1, n: 40, calibrated: true, at: '2026-12-01T00:00:00Z', ...o });

test('familyOf maps known models and throws on an unknown one', () => {
  assert.equal(familyOf('opus'), 'anthropic');
  assert.equal(familyOf('gpt-6-luna'), 'openai');
  assert.equal(familyOf('gemini-2.5-flash'), 'google');
  assert.equal(familyOf('qwen3:8b'), 'alibaba');
  assert.equal(familyOf('qwen2.5:1.5b'), 'alibaba');
  assert.equal(familyOf('gemma3:4b'), 'google');
  assert.throws(() => familyOf('mystery'), /mystery/);
});

test('a judge from the writer family or a subject family is a violation', () => {
  const same = checkRoles({ writer: 'anthropic', judge: 'opus', subjects: ['gemini-2.5-flash'], env: {} });
  assert.equal(same.ok, false);
  assert.ok(same.violations.includes('judge family anthropic equals writer family'));
  const subj = checkRoles({ writer: 'anthropic', judge: 'gemini-2.5-pro', subjects: ['gemini-2.5-flash'], env: {} });
  assert.equal(subj.ok, false);
  assert.ok(subj.violations.some((v) => /judge family google equals subject family/.test(v)));
  assert.equal(checkRoles({ writer: 'anthropic', judge: 'gpt-6-luna', subjects: ['gemini-2.5-flash'], env: {} }).ok, true);
});

test('the same-family override needs a reason', () => {
  const bare = checkRoles({ writer: 'anthropic', judge: 'opus', subjects: [], env: { ALLOW_SAME_FAMILY_JUDGE: '1' } });
  assert.equal(bare.ok, false);
  assert.equal(bare.override, null);
  const ok = checkRoles({ writer: 'anthropic', judge: 'opus', subjects: [], env: { ALLOW_SAME_FAMILY_JUDGE: '1', ALLOW_SAME_FAMILY_JUDGE_REASON: 'smoke' } });
  assert.equal(ok.ok, true);
  assert.deepEqual(ok.override, { reason: 'smoke' });
});

test('judgeFor picks the other family and flags an uncalibrated judge exploratory', () => {
  const subjects = ['gemini-2.5-flash'];
  const none = judgeFor({ writerFamily: 'anthropic', kind: 'stage', subjects, calibration: [] });
  assert.equal(none.backend, 'codex');
  assert.equal(none.exploratory, true);
  assert.equal(judgeFor({ writerFamily: 'openai', kind: 'stage', subjects, calibration: [] }).backend, 'claude');
  const cal = [entry({}), entry({ at: '2026-11-01T00:00:00Z', calibrated: false })];
  assert.equal(judgeFor({ writerFamily: 'anthropic', kind: 'stage', subjects, calibration: cal }).exploratory, false);
  assert.equal(judgeFor({ writerFamily: 'anthropic', kind: 'memory', subjects, calibration: cal }).exploratory, true);
  // the latest entry by `at` decides
  const later = [entry({}), entry({ at: '2026-12-05T00:00:00Z', calibrated: false })];
  assert.equal(judgeFor({ writerFamily: 'anthropic', kind: 'stage', subjects, calibration: later }).exploratory, true);
});

test('judgeFor rejects a writer family with no counterpart judge', () => {
  assert.throws(() => judgeFor({ writerFamily: 'google', kind: 'stage', subjects: [], calibration: [] }), /google/);
});

test('bySlice emits every slice with its own judge and never one pooled number', () => {
  const rows = [
    { writerFamily: 'anthropic', judge: 'codex', exploratory: true, correct: true },
    { writerFamily: 'anthropic', judge: 'codex', exploratory: true, correct: false },
    { writerFamily: 'openai', judge: 'claude', exploratory: true, correct: true },
  ];
  const out = bySlice(rows);
  assert.deepEqual(Object.keys(out).sort(), ['anthropic', 'openai']);
  assert.equal(out.anthropic.n, 2);
  assert.equal(out.anthropic.correct, 0.5);
  assert.deepEqual(out.anthropic.judges, ['codex']);
  assert.deepEqual(out.openai.judges, ['claude']);
  assert.equal(out.anthropic.exploratory, true);
});

test('B5: leniency is per judge kind: each judge latest share correct on that kind only, never mixed', () => {
  const cal = [
    entry({ shareCorrect: 0.5 }), entry({ at: '2026-12-02T00:00:00Z', shareCorrect: 0.6 }), entry({ backend: 'claude', model: 'opus', shareCorrect: 0.7 }),
    entry({ kind: 'memory', at: '2026-12-09T00:00:00Z', shareCorrect: 0.95 }),
  ];
  assert.deepEqual(leniency(cal, 'stage'), { 'codex (gpt-6-luna)': 0.6, 'claude (opus)': 0.7 });
  assert.deepEqual(leniency(cal, 'memory'), { 'codex (gpt-6-luna)': 0.95 });
  assert.deepEqual(leniency([], 'stage'), {});
  assert.throws(() => leniency(cal), /kind/);
});

test('B5: planRoles reports leniency for its own kind', async () => {
  const { planRoles } = await import('./roles.mjs');
  const factories = { createCodexRunner: () => ({ run: async () => ({}) }), createPlanRunner: () => ({ run: async () => ({}) }) };
  const cal = [entry({ shareCorrect: 0.6 }), entry({ kind: 'memory', at: '2026-12-09T00:00:00Z', shareCorrect: 0.95 })];
  const plan = planRoles({ writerFamilies: ['anthropic'], kind: 'stage', calibration: cal, env: {}, factories });
  assert.deepEqual(plan.roles.leniency, { 'codex (gpt-6-luna)': 0.6 });
  assert.equal(plan.roles.leniencyKind, 'stage');
});

test('B1: a JUDGE_MODEL swap never inherits the old model calibration', () => {
  const cal = [entry({})]; // codex / gpt-6-luna / stage, calibrated
  assert.equal(judgeFor({ writerFamily: 'anthropic', kind: 'stage', calibration: cal, env: {} }).exploratory, false);
  const swapped = judgeFor({ writerFamily: 'anthropic', kind: 'stage', calibration: cal, env: { JUDGE_MODEL: 'gpt-7' } });
  assert.equal(swapped.model, 'gpt-7');
  assert.equal(swapped.exploratory, true);
  assert.equal(judgeFor({ writerFamily: 'anthropic', kind: 'stage', calibration: [entry({ model: undefined })], env: {} }).exploratory, true, 'an entry without a model calibrates nobody');
});

test('B4: exploratoryByKind marks a judged number exploratory unless its own kind is calibrated for every judge used', async () => {
  const { exploratoryByKind } = await import('./roles.mjs');
  const cal = [entry({}), entry({ backend: 'claude', model: 'opus' })];
  const judges = [{ backend: 'codex', model: 'gpt-6-luna' }, { backend: 'claude', model: 'opus' }];
  assert.deepEqual(exploratoryByKind({ calibration: cal, judges, kinds: { answer: 'stage', relation: 'stage-relation' } }), { answer: false, relation: true });
  assert.deepEqual(exploratoryByKind({ calibration: [entry({})], judges, kinds: { answer: 'stage' } }), { answer: true }, 'one uncalibrated judge is enough');
  assert.deepEqual(exploratoryByKind({ calibration: cal, judges, kinds: { answer: 'stage' }, forced: true }), { answer: true });
});

test('a Codex failure propagates and never falls back to the Claude runner', async () => {
  let planCalls = 0;
  const runner = runnerFor({
    backend: 'codex', env: {},
    createCodexRunner: () => ({ run: async () => { throw new Error('codex down'); } }),
    createPlanRunner: () => { planCalls += 1; return { run: async () => ({ output: {} }) }; },
  });
  await assert.rejects(runner.run({ system: 's', prompt: 'p', schema: {} }), /codex down/);
  assert.equal(planCalls, 0);
  assert.equal(runner.backend, 'codex');
});

test('planRoles builds one checked runner per writer family and reports violations', async () => {
  const { planRoles } = await import('./roles.mjs');
  const factories = { createCodexRunner: () => ({ run: async () => ({}) }), createPlanRunner: () => ({ run: async () => ({}) }) };
  const plan = planRoles({ writerFamilies: ['anthropic', 'openai'], kind: 'stage', calibration: [], env: {}, factories });
  assert.deepEqual(plan.violations, []);
  assert.equal(plan.byFamily.anthropic.runner.backend, 'codex');
  assert.equal(plan.byFamily.openai.runner.backend, 'claude');
  assert.equal(plan.roles.exploratory, true);
  const clash = planRoles({ writerFamilies: ['anthropic'], kind: 'stage', subjects: ['gpt-6-luna'], calibration: [], env: {}, factories });
  assert.ok(clash.violations.length, 'a Codex judge for a GPT subject is a violation');
});

test('JUDGE_MODEL naming the writer family is caught by the role check on the effective model', async () => {
  const { planRoles, rolesLine } = await import('./roles.mjs');
  const factories = { createCodexRunner: () => ({ run: async () => ({}) }), createPlanRunner: () => ({ run: async () => ({}) }) };
  const bad = planRoles({ writerFamilies: ['anthropic'], kind: 'stage', calibration: [], env: { JUDGE_MODEL: 'opus' }, factories });
  assert.ok(bad.violations.some((v) => /judge family anthropic equals writer family/.test(v)));
  assert.equal(bad.byFamily.anthropic.runner, null);
  const gem = planRoles({ writerFamilies: ['anthropic'], kind: 'stage', calibration: [], env: { JUDGE_MODEL: 'gemini-2.5-pro' }, factories });
  assert.ok(gem.violations.some((v) => /subject family/.test(v)));
  const ok = planRoles({ writerFamilies: ['anthropic'], kind: 'stage', calibration: [], env: { JUDGE_MODEL: 'gpt-6-sol' }, factories });
  assert.deepEqual(ok.violations, []);
  assert.equal(ok.byFamily.anthropic.runner.model, 'gpt-6-sol');
  assert.equal(judgeFor({ writerFamily: 'anthropic', kind: 'stage', calibration: [], env: { JUDGE_MODEL: 'opus' } }).model, 'opus');
  void rolesLine;
});

test('rolesLine prints judges, exploratory and the override reason', async () => {
  const { rolesLine } = await import('./roles.mjs');
  const line = rolesLine({ writers: ['anthropic'], judges: ['codex'], subjects: ['gemini-2.5-flash'], exploratory: true, override: { reason: 'smoke run' } });
  assert.match(line, /judges codex/);
  assert.match(line, /exploratory/);
  assert.match(line, /OVERRIDE: smoke run/);
  assert.doesNotMatch(rolesLine({ writers: ['a'], judges: ['b'], subjects: [], exploratory: false, override: null }), /exploratory|OVERRIDE/);
});
