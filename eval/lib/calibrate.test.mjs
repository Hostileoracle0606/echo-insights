import assert from 'node:assert/strict';
import { test } from 'node:test';

import {
  calibrate, cohensKappa, consistency, eligibleRows, kappaInterval, latestEntry, rubricHash,
} from './calibrate.mjs';

const pairsOf = (spec) => spec.flatMap(([a, b, k]) => Array.from({ length: k }, () => [a, b]));
const FIFTY = pairsOf([['yes', 'yes', 20], ['no', 'no', 20], ['yes', 'no', 5], ['no', 'yes', 5]]);

test('cohensKappa: textbook 50 pairs is 0.6', () => {
  assert.ok(Math.abs(cohensKappa(FIFTY) - 0.6) < 1e-9);
});

test('cohensKappa: identical labels is 1; a constant rater is 0', () => {
  assert.equal(cohensKappa([['a', 'a'], ['b', 'b'], ['a', 'a']]), 1);
  assert.equal(cohensKappa([['a', 'a'], ['a', 'b'], ['a', 'a'], ['a', 'b']]), 0);
});

test('kappaInterval: seeded, and contains the point estimate', () => {
  const a = kappaInterval(FIFTY, { resamples: 1000, seed: 1 });
  const b = kappaInterval(FIFTY, { resamples: 1000, seed: 1 });
  assert.deepEqual(a, b);
  assert.ok(a.lower <= 0.6 && 0.6 <= a.upper, JSON.stringify(a));
  assert.ok(a.lower < a.upper);
});

test('consistency: share of positions with the same verdict', () => {
  assert.equal(consistency(['a', 'b'], ['a', 'c']), 0.5);
});

test('rubricHash: sha256 over prompt and schema, key-order independent', () => {
  const h = rubricHash('sys', { a: 1, b: [1, 2] });
  assert.match(h, /^[0-9a-f]{64}$/);
  assert.equal(h, rubricHash('sys', { b: [1, 2], a: 1 }));
  assert.notEqual(h, rubricHash('sys2', { a: 1, b: [1, 2] }));
});

// ---- fixtures ----
let ids = 0;
const memoryRow = (writtenAt, verdictClass = ['correct', 'stale', 'abstain'][ids % 3]) => {
  ids += 1;
  const value = verdictClass === 'abstain'
    ? { expect_retrieved: [], expect_not_retrieved: ['Rook Hale'] }
    : verdictClass === 'stale'
      ? { expect_retrieved: ['Dalton'], stale_text: 'Dayton' }
      : { expect_retrieved: [`Person ${ids}`], expect_not_retrieved: ['Rook Hale'] };
  return {
    id: `m${ids}`, kind: 'memory', verdictClass, author: 'human', writtenAt,
    history: [{ session: 1, turns: ['My friend moved to Dalton.'] }], ask: 'Where did my friend move?',
    labels: [{ by: 'owner', verdictClass, value }], resolved: { verdictClass, value },
  };
};
const aliasRow = (writtenAt) => {
  ids += 1;
  return {
    id: `a${ids}`, kind: 'alias', verdictClass: 'same', author: 'human', writtenAt,
    history: [{ session: 1, turns: ['Sam from work called.'] }], ask: 'Sam called again.',
    entities: [{ id: 'e1', name: 'Sam Ortiz' }, { id: 'e2', name: 'Sam Lee' }],
    labels: [{ by: 'owner', verdictClass: 'same', value: { entityId: 'e1' } }],
    resolved: { verdictClass: 'same', value: { entityId: 'e1' } },
  };
};
const rows = (n, at, make = memoryRow) => Array.from({ length: n }, () => make(at));
const perfect = async (item) => item.expect;
const runner = { backend: 'codex', model: 'gpt-6-luna' };
const T0 = '2026-12-01T00:00:00.000Z';

test('calibrate: a perfect judge on 60 memory rows is calibrated; alias rows are ignored for kind memory', async () => {
  const log = [];
  const out = await calibrate({ runner, anchorRows: [...rows(60, T0), ...rows(60, T0, aliasRow)], kind: 'memory', rubric: 'R1', judgeOne: perfect, log, now: '2026-12-02T00:00:00.000Z' });
  assert.equal(out.n, 60);
  assert.equal(out.kappa, 1);
  assert.equal(out.consistency, 1);
  assert.equal(out.rawAgreement, 1);
  assert.equal(out.calibrated, true);
  assert.equal(out.backend, 'codex');
  assert.equal(out.model, 'gpt-6-luna');
  assert.equal(out.rubric, 'R1');
  assert.equal(out.shareCorrect, 0.5);
  assert.equal(log.length, 1);
  assert.equal(log[0].rubric, 'R1');
});

test('calibrate: each candidate is judged twice, in different positions', async () => {
  const seen = new Map();
  let position = 0;
  await calibrate({ runner, anchorRows: rows(5, T0), kind: 'memory', rubric: 'R1', log: [],
    judgeOne: async (item) => { (seen.get(item.id) ?? seen.set(item.id, []).get(item.id)).push(position++); return item.expect; } });
  assert.equal(seen.size, 10);
  for (const [, at] of seen) {
    assert.equal(at.length, 2);
    assert.notEqual(at[0] % 10, at[1] % 10);
  }
});

test('calibrate: a judge that flips on its second showing is not calibrated', async () => {
  const shown = new Set();
  const flip = async (item) => {
    if (!shown.has(item.id)) { shown.add(item.id); return item.expect; }
    return item.expect === 'correct' ? 'wrong' : 'correct';
  };
  const out = await calibrate({ runner, anchorRows: rows(60, T0), kind: 'memory', rubric: 'R1', judgeOne: flip, log: [] });
  assert.equal(out.consistency, 0);
  assert.equal(out.calibrated, false);
});

test('calibrate: 59 rows is not calibrated even with a perfect judge', async () => {
  const out = await calibrate({ runner, anchorRows: rows(59, T0), kind: 'memory', rubric: 'R1', judgeOne: perfect, log: [] });
  assert.equal(out.n, 59);
  assert.equal(out.calibrated, false);
});

test('calibrate: kind stage uses memory rows; no eligible rows gives n=0 without judge calls', async () => {
  const stage = await calibrate({ runner, anchorRows: rows(3, T0), kind: 'stage', rubric: 'S', judgeOne: perfect, log: [] });
  assert.equal(stage.n, 3);
  let calls = 0;
  const log = [];
  const empty = await calibrate({ runner, anchorRows: [], kind: 'memory', rubric: 'R1', judgeOne: async () => { calls += 1; return 'correct'; }, log });
  assert.equal(calls, 0);
  assert.equal(empty.n, 0);
  assert.equal(empty.calibrated, false);
  assert.equal(empty.kappa, null);
  assert.equal(log.length, 1);
});

test('locked rubric: after a failed R1 attempt, R2 on the same rows has n=0; rows written after R2 started are used', async () => {
  const log = [];
  const old = rows(60, T0);
  const bad = async () => 'correct';
  const r1 = await calibrate({ runner, anchorRows: old, kind: 'memory', rubric: 'R1', judgeOne: bad, log, now: '2026-12-02T00:00:00.000Z' });
  assert.equal(r1.calibrated, false);
  const r2 = await calibrate({ runner, anchorRows: old, kind: 'memory', rubric: 'R2', judgeOne: perfect, log, now: '2026-12-03T00:00:00.000Z' });
  assert.equal(r2.n, 0);
  assert.equal(r2.calibrated, false);
  const fresh = rows(60, '2026-12-04T00:00:00.000Z');
  const again = await calibrate({ runner, anchorRows: [...old, ...fresh], kind: 'memory', rubric: 'R2', judgeOne: perfect, log, now: '2026-12-05T00:00:00.000Z' });
  assert.equal(again.n, 60);
  assert.equal(again.calibrated, true);
  assert.equal(log.length, 3);
});

test('B2a: the rubric lock is per kind ACROSS backends', () => {
  const log = [{ backend: 'codex', kind: 'memory', rubric: 'R1', at: '2026-12-02T00:00:00.000Z' }];
  const anchor = rows(4, T0);
  assert.equal(eligibleRows({ anchorRows: anchor, log, backend: 'codex', kind: 'memory', rubric: 'R2' }).length, 0);
  assert.equal(eligibleRows({ anchorRows: anchor, log, backend: 'claude', kind: 'memory', rubric: 'R2' }).length, 0, 'a rubric revised after codex tried R1 cannot calibrate on those rows through claude');
  assert.equal(eligibleRows({ anchorRows: anchor, log, backend: 'codex', kind: 'stage', rubric: 'R2' }).length, 4);
  assert.equal(eligibleRows({ anchorRows: anchor, log, backend: 'claude', kind: 'memory', rubric: 'R1' }).length, 4, 'the same rubric on another backend is not a revision');
});

test('B2c: each attempt logs the rows it saw, and a different rubric never sees them, whatever their writtenAt', async () => {
  const log = [];
  const anchor = rows(3, '2026-12-02T12:00:00.000Z');
  const r1 = await calibrate({ runner, anchorRows: anchor, kind: 'memory', rubric: 'R1', judgeOne: perfect, log, now: '2026-12-02T00:00:00.000Z' });
  assert.deepEqual(r1.rowIds, anchor.map((r) => r.id));
  // R1's attempt time is before these rows' writtenAt, so the time cutoff alone would let R2 see them.
  assert.equal(eligibleRows({ anchorRows: anchor, log, kind: 'memory', rubric: 'R2' }).length, 0);
  const fresh = rows(2, '2026-12-03T00:00:00.000Z');
  assert.deepEqual(eligibleRows({ anchorRows: [...anchor, ...fresh], log, kind: 'memory', rubric: 'R2' }).map((r) => r.id), fresh.map((r) => r.id));
});

test('B2b: the rubric hash covers the input template, verdict mapping, rubric version and calibration version', async () => {
  const { CALIBRATION_VERSION } = await import('./calibrate.mjs');
  assert.equal(typeof CALIBRATION_VERSION, 'number');
  const tpl = (x) => `<q>${x}</q>`;
  const tpl2 = (x) => `<question>${x}</question>`;
  const map = (v) => (v === 'stale' ? 'wrong' : 'correct');
  const map2 = (v) => (v === 'wrong' ? 'wrong' : 'correct');
  const base = rubricHash('sys', { a: 1 }, { template: [tpl], verdict: [map], version: 1 });
  assert.equal(base, rubricHash('sys', { a: 1 }, { template: [tpl], verdict: [map], version: 1 }));
  assert.notEqual(base, rubricHash('sys', { a: 1 }, { template: [tpl2], verdict: [map], version: 1 }), 'input template');
  assert.notEqual(base, rubricHash('sys', { a: 1 }, { template: [tpl], verdict: [map2], version: 1 }), 'verdict mapping');
  assert.notEqual(base, rubricHash('sys', { a: 1 }, { template: [tpl], verdict: [map], version: 2 }), 'rubric version');
  assert.notEqual(rubricHash('sys', { a: 1 }), rubricHash('sys', { a: 1 }, { template: [tpl] }));
});

test('B1: latestEntry and R17 reuse are per model', () => {
  const cal = [
    { backend: 'codex', model: 'gpt-6-luna', kind: 'memory', at: '2026-12-01', n: 1 },
    { backend: 'codex', model: 'gpt-7', kind: 'memory', at: '2026-12-03', n: 3 },
  ];
  assert.equal(latestEntry(cal, 'codex', 'memory', 'gpt-6-luna').n, 1);
  assert.equal(latestEntry(cal, 'codex', 'memory', 'gpt-7').n, 3);
});

test('latestEntry picks the newest by at for (backend, kind)', () => {
  const cal = [
    { backend: 'codex', kind: 'memory', at: '2026-12-01', n: 1 },
    { backend: 'codex', kind: 'memory', at: '2026-12-03', n: 3 },
    { backend: 'codex', kind: 'stage', at: '2026-12-04', n: 4 },
  ];
  assert.equal(latestEntry(cal, 'codex', 'memory').n, 3);
  assert.equal(latestEntry(cal, 'claude', 'memory'), undefined);
});

test('runCalibration: missing anchor file gives an n=0 entry, logged and written to calibration.json', async () => {
  const { mkdtempSync, readFileSync, writeFileSync } = await import('node:fs');
  const { tmpdir } = await import('node:os');
  const { join } = await import('node:path');
  const { runCalibration } = await import('./calibrate.mjs');
  const dir = mkdtempSync(join(tmpdir(), 'cal-'));
  const first = await runCalibration({ anchorPath: join(dir, 'none.jsonl'), resultsDir: dir, runner, kind: 'memory', rubric: 'R1', judgeOne: perfect, now: '2026-12-02T00:00:00.000Z' });
  assert.equal(first.n, 0);
  assert.equal(first.calibrated, false);
  writeFileSync(join(dir, 'anchor.jsonl'), `${rows(3, T0).map((r) => JSON.stringify(r)).join('\n')}\n`);
  const second = await runCalibration({ anchorPath: join(dir, 'anchor.jsonl'), resultsDir: dir, runner, kind: 'memory', rubric: 'R1', judgeOne: perfect, now: '2026-12-03T00:00:00.000Z' });
  assert.equal(second.n, 3);
  const cal = JSON.parse(readFileSync(join(dir, 'calibration.json'), 'utf8'));
  assert.equal(cal.length, 2);
  assert.equal(latestEntry(cal, 'codex', 'memory').n, 3);
  const log = readFileSync(join(dir, 'calibration-log.jsonl'), 'utf8').trim().split('\n').map((l) => JSON.parse(l));
  assert.deepEqual(log.map((e) => e.n), [0, 3]);
  // the log is read back: a new rubric now locks out those rows
  const r2 = await runCalibration({ anchorPath: join(dir, 'anchor.jsonl'), resultsDir: dir, runner, kind: 'memory', rubric: 'R2', judgeOne: perfect, now: '2026-12-04T00:00:00.000Z' });
  assert.equal(r2.n, 0);
});

test('R18: memory correct rows without a distractor are skipped for kind memory, not for stage', async () => {
  const bare = memoryRow(T0, 'correct');
  bare.resolved = { verdictClass: 'correct', value: { expect_retrieved: ['Dalton'] } };
  bare.labels = [{ by: 'owner', ...bare.resolved }];
  const anchor = [...rows(4, T0), bare];
  const seen = new Set();
  const mem = await calibrate({ runner, anchorRows: anchor, kind: 'memory', rubric: 'R1', log: [], judgeOne: async (i) => { seen.add(i.rowId); return i.expect; } });
  assert.equal(mem.n, 4);
  assert.equal(mem.skipped, 1);
  assert.ok(!seen.has(bare.id));
  const stage = await calibrate({ runner, anchorRows: anchor, kind: 'stage', rubric: 'S', log: [], judgeOne: perfect });
  assert.equal(stage.n, 5);
  assert.equal(stage.skipped, 0);
});

test('R17: identical inputs reuse the stored entry with zero judge calls; a changed row recalibrates', async () => {
  const log = [];
  const anchor = rows(4, T0);
  let calls = 0;
  const counting = async (i) => { calls += 1; return i.expect; };
  const first = await calibrate({ runner, anchorRows: anchor, kind: 'memory', rubric: 'R1', judgeOne: counting, log, now: '2026-12-02T00:00:00.000Z' });
  assert.match(first.anchorHash, /^[0-9a-f]{64}$/);
  const made = calls;
  assert.ok(made > 0);
  const again = await calibrate({ runner, anchorRows: [...anchor].reverse(), kind: 'memory', rubric: 'R1', judgeOne: counting, log, now: '2026-12-03T00:00:00.000Z' });
  assert.equal(calls, made);
  assert.equal(again, first);
  assert.equal(log.length, 1);
  // a different model, rubric or anchor row recalibrates
  await calibrate({ runner: { ...runner, model: 'gpt-7' }, anchorRows: anchor, kind: 'memory', rubric: 'R1', judgeOne: counting, log, now: '2026-12-04T00:00:00.000Z' });
  assert.equal(log.length, 2);
  const changed = anchor.map((r, i) => (i === 0 ? { ...r, ask: 'Where did my friend go?' } : r));
  const before = calls;
  const re = await calibrate({ runner: { ...runner, model: 'gpt-7' }, anchorRows: changed, kind: 'memory', rubric: 'R1', judgeOne: counting, log, now: '2026-12-05T00:00:00.000Z' });
  assert.ok(calls > before);
  assert.notEqual(re.anchorHash, first.anchorHash);
  assert.equal(log.length, 3);
});

test('R17: runCalibration does not rewrite files on reuse', async () => {
  const { mkdtempSync, readFileSync, writeFileSync } = await import('node:fs');
  const { tmpdir } = await import('node:os');
  const { join } = await import('node:path');
  const { runCalibration } = await import('./calibrate.mjs');
  const dir = mkdtempSync(join(tmpdir(), 'cal-'));
  writeFileSync(join(dir, 'anchor.jsonl'), `${rows(3, T0).map((r) => JSON.stringify(r)).join('\n')}\n`);
  const args = { anchorPath: join(dir, 'anchor.jsonl'), resultsDir: dir, runner, kind: 'memory', rubric: 'R1', judgeOne: perfect };
  await runCalibration({ ...args, now: '2026-12-02T00:00:00.000Z' });
  let calls = 0;
  const out = await runCalibration({ ...args, judgeOne: async (i) => { calls += 1; return i.expect; }, now: '2026-12-03T00:00:00.000Z' });
  assert.equal(calls, 0);
  assert.equal(out.at, '2026-12-02T00:00:00.000Z');
  assert.equal(readFileSync(join(dir, 'calibration-log.jsonl'), 'utf8').trim().split('\n').length, 1);
  assert.equal(JSON.parse(readFileSync(join(dir, 'calibration.json'), 'utf8')).length, 1);
});

test('R18 extended: abstain and stale memory rows without stale text or a distractor are skipped for kind memory', async () => {
  const bare = (verdictClass, value) => {
    const r = memoryRow(T0, verdictClass);
    r.resolved = { verdictClass, value };
    r.labels = [{ by: 'owner', ...r.resolved }];
    return r;
  };
  const abstain = bare('abstain', { expect_retrieved: [] });
  const stale = bare('stale', { expect_retrieved: ['Dalton'] });
  const anchor = [...rows(3, T0), abstain, stale];
  const seen = new Set();
  const mem = await calibrate({ runner, anchorRows: anchor, kind: 'memory', rubric: 'R1', log: [], judgeOne: async (i) => { seen.add(i.rowId); return i.expect; } });
  assert.equal(mem.n, 3);
  assert.equal(mem.skipped, 2);
  assert.ok(!seen.has(abstain.id) && !seen.has(stale.id));
  const stage = await calibrate({ runner, anchorRows: anchor, kind: 'stage', rubric: 'S', log: [], judgeOne: perfect });
  assert.equal(stage.n, 5);
});
