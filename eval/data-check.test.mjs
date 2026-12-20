import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';

import { exitCode, formatLine, runChecks } from './data-check.mjs';

const CAL = [{ backend: 'codex', model: 'gpt-6-luna', kind: 'alias', calibrated: true, at: '2026-12-01' }, { backend: 'claude', model: 'opus', kind: 'alias', calibrated: true, at: '2026-12-01' }];

function card(over = {}) {
  return {
    summary: { split: 'test', smoke: false, purpose: 'eval' },
    writers: [{ family: 'anthropic', model: 'opus', share: 1 }],
    judges: [{ role: 'primary', writerFamily: 'anthropic', kind: 'alias', backend: 'codex', model: 'gpt-6-luna' }],
    labelError: { status: 'pass', reviewed: 200, point: 0.01, upper95: 0.04 },
    upstream: [],
    ...over,
  };
}

/** Builds an alias-layout split and returns { dir, run(overrides) }. */
function fixture({ cardOver, diversity, fidelity, manifest = {}, cases, calibration = CAL, cardRun = { status: 0, stdout: '' }, divRun = { status: 0, stdout: '' }, env = {}, selfReference = false } = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'dc-'));
  const split = join(dir, 'test');
  mkdirSync(split);
  // A reference version distinct from the split (a self-reference is reported as skipped, C2).
  const ref = join(dir, 'reference');
  mkdirSync(ref);
  writeFileSync(join(ref, 'manifest.json'), JSON.stringify({ version: 'test@reference000' }));
  writeFileSync(join(split, 'cases.jsonl'), (cases ?? [{ id: 'c1', writer: { family: 'anthropic', model: 'opus' }, text: 'x', candidates: [{ name: 'Nolan Everly' }] }]).map((c) => JSON.stringify(c)).join('\n'));
  writeFileSync(join(split, 'manifest.json'), JSON.stringify({ writers: [{ family: 'anthropic', model: 'opus', share: 1 }], leakage: 'clean', heldOutLeakage: 'clean', heldOutNameCollisions: 'clean', ...manifest }));
  writeFileSync(join(split, 'card.json'), JSON.stringify(card(cardOver)));
  writeFileSync(join(split, 'diversity.json'), JSON.stringify(diversity ?? { status: 'ok', skewOk: true, familySkew: [], checks: [] }));
  if (fidelity) writeFileSync(join(split, 'fidelity.json'), JSON.stringify(fidelity));
  const calls = [];
  const runner = (cmd, args) => {
    calls.push([cmd, ...args]);
    if (/dataqa\.card/.test(args.join(' '))) return cardRun;
    if (divRun.status <= 1) writeFileSync(join(split, 'diversity.json'), JSON.stringify(diversity ?? { status: 'ok', skewOk: true, familySkew: [], checks: [] })); // the child writes it
    return divRun;
  };
  const run = (extra = {}) => runChecks({ splitDir: split, reference: selfReference ? split : ref, runner, calibration, env, memoryScenariosDir: join(dir, 'none'), anchorPath: join(dir, 'none.jsonl'), ...extra });
  return { split, ref, calls, run };
}
const okRunner = (split) => (cmd, args) => { if (/diversity/.test(args.join(' '))) writeFileSync(join(split, 'diversity.json'), JSON.stringify({ status: 'ok', skewOk: true, familySkew: [], checks: [] })); return { status: 0, stdout: '' }; };
const by = (lines, name) => lines.find((l) => l.check === name);

test('all green: every line ok, exit 0, one line per check in a stable format', () => {
  const lines = fixture().run();
  assert.ok(lines.every((l) => ['ok', 'skipped'].includes(l.status)), JSON.stringify(lines));
  assert.equal(exitCode(lines), 0);
  assert.match(formatLine(by(lines, 'leakage')), /^leakage: ok — /);
  for (const n of ['lineage', 'depth', 'upstream', 'label-error', 'roles', 'leakage', 'diversity-skew', 'diversity-drift', 'fidelity']) assert.ok(by(lines, n), n);
});

test('the child commands run with the split dir, reference and previous', () => {
  const f = fixture();
  f.run();
  assert.ok(f.calls.some((c) => c.includes('dataqa.card') && c.includes(f.split)));
  assert.ok(f.calls.some((c) => c.includes('dataqa.diversity') && c.includes('--reference')));
});

test('a card violation fails the check that names it', () => {
  const lines = fixture({ cardRun: { status: 1, stdout: 'violation: training labels must be depth 0\n' } }).run();
  assert.equal(by(lines, 'depth').status, 'fail');
  assert.match(by(lines, 'depth').reason, /depth 0/);
  assert.equal(exitCode(lines), 1);
  const up = fixture({ cardRun: { status: 1, stdout: 'violation: inputs from a model stage need upstream error rates\n' } }).run();
  assert.equal(by(up, 'upstream').status, 'fail');
  const lin = fixture({ cardRun: { status: 1, stdout: 'violation: unknown lineage: writers missing\n' } }).run();
  assert.equal(by(lin, 'lineage').status, 'fail');
});

test('a card that fails only on label error leaves lineage ok', () => {
  const lines = fixture({ cardRun: { status: 1, stdout: 'violation: unreviewed\n' }, cardOver: { labelError: { status: 'unreviewed', reviewed: 0 } } }).run();
  assert.equal(by(lines, 'lineage').status, 'ok');
  assert.equal(by(lines, 'label-error').status, 'fail');
});

test('label error: continue on test fails and says to review the next batch; on train only warns', () => {
  const cont = { labelError: { status: 'continue', reviewed: 100, point: 0.02, upper95: 0.07 } };
  const t = fixture({ cardOver: cont }).run();
  assert.equal(by(t, 'label-error').status, 'fail');
  assert.match(by(t, 'label-error').reason, /review the next batch/);
  assert.equal(exitCode(t), 1);
  const tr = fixture({ cardOver: { ...cont, summary: { split: 'train', purpose: 'training' } } }).run();
  assert.equal(by(tr, 'label-error').status, 'warn');
  assert.equal(exitCode(tr), 0);
});

test('label error: unreviewed fails on test and warns on train; fail state fails on test', () => {
  const un = { labelError: { status: 'unreviewed', reviewed: 0 } };
  assert.equal(by(fixture({ cardOver: un }).run(), 'label-error').status, 'fail');
  assert.match(by(fixture({ cardOver: un }).run(), 'label-error').reason, /unreviewed/);
  assert.equal(by(fixture({ cardOver: { ...un, summary: { split: 'train' } } }).run(), 'label-error').status, 'warn');
  const bad = fixture({ cardOver: { labelError: { status: 'fail', reviewed: 200, point: 0.09, upper95: 0.12 } } }).run();
  assert.equal(by(bad, 'label-error').status, 'fail');
});

test('same-family judge is a roles failure; an override with a reason is a warning that carries the reason', () => {
  const bad = { judges: [{ role: 'primary', writerFamily: 'anthropic', kind: 'alias', backend: 'claude', model: 'opus' }] };
  const lines = fixture({ cardOver: bad }).run();
  assert.equal(by(lines, 'roles').status, 'fail');
  assert.match(by(lines, 'roles').reason, /judge family anthropic equals writer family/);
  const ov = fixture({ cardOver: bad, env: { ALLOW_SAME_FAMILY_JUDGE: '1', ALLOW_SAME_FAMILY_JUDGE_REASON: 'no other judge today' } }).run();
  assert.equal(by(ov, 'roles').status, 'warn');
  assert.match(by(ov, 'roles').reason, /no other judge today/);
  assert.equal(exitCode(ov), 0);
});

test('a judge that equals the subject family fails', () => {
  const lines = fixture({ cardOver: { judges: [{ role: 'qa', family: 'google', model: 'gemini-2.5-pro' }] } }).run();
  assert.equal(by(lines, 'roles').status, 'fail');
  assert.match(by(lines, 'roles').reason, /equals subject family/);
});

test('uncalibrated judges: exit 0, every judged line is exploratory', () => {
  const f = fixture({ calibration: [], cardOver: { qa: { status: 'done', judge: { family: 'alibaba', model: 'qwen2.5:1.5b' }, rows: 10, passed: 8, disagreements: 2 }, judges: [{ role: 'qa', family: 'alibaba', model: 'qwen2.5:1.5b' }, { role: 'primary', writerFamily: 'anthropic', kind: 'alias', backend: 'codex', model: 'gpt-6-luna' }] } });
  const lines = f.run();
  assert.equal(by(lines, 'roles').status, 'exploratory');
  assert.equal(by(lines, 'qa').status, 'exploratory');
  assert.equal(exitCode(lines), 0);
});

test('leakage: a recorded collision fails; a held-out name collision found now fails', () => {
  const rec = fixture({ manifest: { heldOutLeakage: [{ testId: 'c1', otherId: 'a', reason: 'near-duplicate' }] } }).run();
  assert.equal(by(rec, 'leakage').status, 'fail');
  assert.match(by(rec, 'leakage').reason, /held-out/);
  const f = fixture();
  const dir = join(f.split, '..');
  writeFileSync(join(dir, 'anchor.jsonl'), `${JSON.stringify({ id: 'a1', ask: 'who?', entities: [{ name: 'Nolan Everly' }], history: [] })}\n`);
  const lines = runChecks({ splitDir: f.split, reference: f.split, runner: okRunner(f.split), calibration: CAL, env: {}, memoryScenariosDir: join(dir, 'none'), anchorPath: join(dir, 'anchor.jsonl') });
  assert.equal(by(lines, 'leakage').status, 'fail');
  assert.match(by(lines, 'leakage').reason, /Nolan Everly/);
});

test('diversity: warn is a warning; fail fails and names the check; insufficient exits 0 with a warning', () => {
  const warn = fixture({ diversity: { status: 'warn', skewOk: true, familySkew: [], checks: [{ name: 'matched:distinct2', p: 0.01, flagged: true, failed: false }] } }).run();
  assert.equal(by(warn, 'diversity-drift').status, 'warn');
  assert.match(by(warn, 'diversity-drift').reason, /matched:distinct2/);
  assert.equal(exitCode(warn), 0);
  const fail = fixture({ diversity: { status: 'fail', skewOk: true, familySkew: [], checks: [{ name: 'mix:aliasKind', p: 0.0001, flagged: true, failed: true }] }, divRun: { status: 1, stdout: '' } }).run();
  assert.equal(by(fail, 'diversity-drift').status, 'fail');
  assert.match(by(fail, 'diversity-drift').reason, /mix:aliasKind/);
  assert.equal(exitCode(fail), 1);
  const skew = fixture({ diversity: { status: 'fail', skewOk: false, familySkew: [{ family: 'new', lossRate: 0.4, overall: 0.1, alarm: true }], checks: [] }, divRun: { status: 1, stdout: '' } }).run();
  assert.equal(by(skew, 'diversity-skew').status, 'fail');
  assert.match(by(skew, 'diversity-skew').reason, /new/);
  const ins = fixture({ diversity: { status: 'insufficient', skewOk: true, familySkew: [], checks: [] } }).run();
  assert.equal(by(ins, 'diversity-drift').status, 'insufficient');
  assert.equal(exitCode(ins), 0);
});

test('fidelity: absent or skipped is skipped; a gap is a warning; neither fails', () => {
  assert.equal(by(fixture().run(), 'fidelity').status, 'skipped');
  assert.equal(by(fixture({ fidelity: { status: 'skipped', reason: 'no reference' } }).run(), 'fidelity').status, 'skipped');
  const gap = fixture({ fidelity: { status: 'ok', gap: true } }).run();
  assert.equal(by(gap, 'fidelity').status, 'warn');
  assert.equal(exitCode(gap), 0);
  assert.equal(by(fixture({ fidelity: { status: 'ok', gap: false } }).run(), 'fidelity').status, 'ok');
});

test('stage layout: writer family comes from the record, role-correct judge from judgeFor', () => {
  const dir = mkdtempSync(join(tmpdir(), 'dc-'));
  const split = join(dir, 'test');
  mkdirSync(split);
  writeFileSync(join(split, 'worlds.jsonl'), `${JSON.stringify({ writer: { family: 'openai', model: 'gpt-6-luna' }, world: { id: 'w1', finalGraph: { entities: [{ name: 'Zed Quill', aliases: [] }] } }, written: { turns: [{ text: 'hi there' }], queries: [{ id: 'q1', text: 'who is zed' }] } })}\n`);
  writeFileSync(join(split, 'manifest.json'), JSON.stringify({ leakage: 'clean' }));
  writeFileSync(join(split, 'card.json'), JSON.stringify(card({ judges: undefined, qa: undefined })));
  writeFileSync(join(split, 'diversity.json'), JSON.stringify({ status: 'ok', skewOk: true, familySkew: [], checks: [] }));
  const lines = runChecks({ splitDir: split, reference: split, runner: okRunner(split), calibration: [], env: {}, memoryScenariosDir: join(dir, 'n'), anchorPath: join(dir, 'n.jsonl') });
  assert.equal(by(lines, 'roles').status, 'exploratory');
  assert.match(by(lines, 'roles').reason, /openai/);
  assert.equal(by(lines, 'qa').status, 'skipped');
  assert.equal(exitCode(lines), 0);
});

test('a diversity child that crashes never passes on a stale diversity.json', () => {
  const f = fixture({ divRun: { status: 2, stdout: '', stderr: 'Traceback: boom' } });
  writeFileSync(join(f.split, 'diversity.json'), JSON.stringify({ status: 'ok', skewOk: true, familySkew: [], checks: [] }));
  const lines = f.run();
  assert.equal(by(lines, 'diversity-drift').status, 'fail');
  assert.match(by(lines, 'diversity-drift').reason, /diversity child exited 2/);
  assert.equal(by(lines, 'diversity-skew').status, 'fail');
  assert.equal(exitCode(lines), 1);
});

test('diversity exit status must agree with diversity.json: exit 1 iff status fail', () => {
  const okFile = { status: 'ok', skewOk: true, familySkew: [], checks: [] };
  const a = fixture({ diversity: okFile, divRun: { status: 1, stdout: '' } }).run();
  assert.match(by(a, 'diversity-drift').reason, /diversity child exited 1 but diversity.json status is ok/);
  assert.equal(exitCode(a), 1);
  const b = fixture({ diversity: { ...okFile, status: 'fail' }, divRun: { status: 0, stdout: '' } }).run();
  assert.match(by(b, 'diversity-drift').reason, /diversity child exited 0 but diversity.json status is fail/);
  assert.equal(exitCode(b), 1);
});

test('B1: calibration is matched by model; a recorded judge is read as recorded, not through today\'s JUDGE_MODEL', () => {
  const swapped = fixture({ env: { JUDGE_MODEL: 'gpt-7' } }).run();
  assert.equal(by(swapped, 'roles').status, 'ok', 'the recorded gpt-6-luna judge keeps its own calibration');
  assert.match(by(swapped, 'roles').reason, /gpt-6-luna/);
  const otherModel = [{ backend: 'codex', model: 'gpt-7', kind: 'alias', calibrated: true, at: '2026-12-05' }];
  assert.equal(by(fixture({ calibration: otherModel }).run(), 'roles').status, 'exploratory', 'another model\'s calibration is not inherited');
  const noModel = [{ backend: 'codex', kind: 'alias', calibrated: true, at: '2026-12-05' }];
  assert.equal(by(fixture({ calibration: noModel }).run(), 'roles').status, 'exploratory');
});

test('B6: the Qwen QA judge is calibrated as kind alias, the kind calibrate() can actually produce', async () => {
  const { calibrate } = await import('./lib/calibrate.mjs');
  const anchorRows = Array.from({ length: 60 }, (_, i) => ({
    id: `a${i}`, kind: 'alias', verdictClass: ['same', 'pick', 'new', 'ambiguous'][i % 4], author: 'human', writtenAt: '2026-12-01T00:00:00Z',
    history: [{ session: 1, turns: ['Met Dana.'] }], ask: 'Who is Dana?', entities: [{ id: 'e1', name: 'Dana Orlov' }, { id: 'e2', name: 'Dana Pike' }],
    resolved: { verdictClass: ['same', 'pick', 'new', 'ambiguous'][i % 4], value: { entityId: i % 4 < 2 ? 'e1' : null } },
  }));
  const qwen = { backend: 'ollama', model: 'qwen2.5:1.5b' };
  const entry = await calibrate({ runner: qwen, anchorRows, kind: 'alias', rubric: 'Q1', judgeOne: async (item) => item.expect, log: [] });
  assert.equal(entry.calibrated, true);
  const qa = { judge: { family: 'alibaba', model: 'qwen2.5:1.5b' }, rows: 10, passed: 9, disagreements: 1 };
  assert.equal(by(fixture({ cardOver: { qa }, calibration: [...CAL, entry] }).run(), 'qa').status, 'ok');
  const legacyQa = [...CAL, { ...entry, kind: 'qa' }];
  assert.equal(by(fixture({ cardOver: { qa }, calibration: legacyQa }).run(), 'qa').status, 'exploratory', "a 'qa' kind entry is not the QA judge's calibration");
});

const divArgs = (f) => f.calls.find((c) => c.includes('dataqa.diversity'));

test('C1: without --previous the gate compares with versions/<manifest.previousVersion> when it is archived', () => {
  const f = fixture({ manifest: { version: 'test@new000000000', previousVersion: 'test@old000000000' } });
  f.run();
  assert.ok(!divArgs(f).includes('--previous'), 'no archived dir: no previous');
  mkdirSync(join(f.split, 'versions', 'test@old000000000'), { recursive: true });
  f.calls.length = 0;
  f.run();
  const args = divArgs(f);
  assert.equal(args[args.indexOf('--previous') + 1], join(f.split, 'versions', 'test@old000000000'));
  f.calls.length = 0;
  f.run({ previous: '/explicit/prev' });
  assert.equal(divArgs(f)[divArgs(f).indexOf('--previous') + 1], '/explicit/prev', 'an explicit --previous wins');
});

test('C2: a split compared with itself reports drift as skipped, never ok', () => {
  const self = fixture({ selfReference: true, manifest: { version: 'test@same00000000' } }).run();
  assert.equal(by(self, 'diversity-drift').status, 'skipped');
  assert.match(by(self, 'diversity-drift').reason, /reference is this version itself/);
  // A different dir holding the same version is a self-reference too.
  const f = fixture({ manifest: { version: 'test@same00000000' } });
  writeFileSync(join(f.ref, 'manifest.json'), JSON.stringify({ version: 'test@same00000000' }));
  assert.equal(by(f.run(), 'diversity-drift').status, 'skipped');
  // Checks against a previous version still count under a self-reference.
  const prev = fixture({ selfReference: true, diversity: { status: 'warn', skewOk: true, familySkew: [], checks: [{ name: 'matched:distinct2', p: 0.9, flagged: false }, { name: 'prev:matched:distinct2', p: 0.001, flagged: true, failed: false }] } }).run();
  assert.equal(by(prev, 'diversity-drift').status, 'warn');
  assert.match(by(prev, 'diversity-drift').reason, /prev:matched:distinct2/);
  assert.equal(by(fixture().run(), 'diversity-drift').status, 'ok', 'a distinct reference with no flags is ok');
});

test('C3: duplicated lines over 5% of the split fail deterministically; a clean split passes', () => {
  const mk = (i, text) => ({ id: `c${i}`, writer: { family: 'anthropic', model: 'opus' }, text, candidates: [{ name: 'Nolan Everly' }] });
  const distinct = Array.from({ length: 40 }, (_, i) => mk(i, `line ${i} talks about topic number ${i} with words w${i}a w${i}b w${i}c`));
  assert.equal(by(fixture({ cases: distinct }).run(), 'duplicates').status, 'ok');
  const dup = distinct.map((c, i) => (i < 4 ? { ...c, text: distinct[39].text } : c)); // 4 of 40 = 10%
  const lines = fixture({ cases: dup }).run();
  assert.equal(by(lines, 'duplicates').status, 'fail');
  assert.match(by(lines, 'duplicates').reason, /duplicate case lines: 4 of 40/);
  assert.equal(exitCode(lines), 1);
  const two = distinct.map((c, i) => (i < 2 ? { ...c, text: distinct[39].text } : c)); // 2 of 40 = 5%: at the limit, not over
  assert.equal(by(fixture({ cases: two }).run(), 'duplicates').status, 'ok');
});

test('D1: a card with no split or an unknown split gets the gated rules (fail closed)', () => {
  const un = { status: 'unreviewed', reviewed: 0 };
  for (const summary of [{ purpose: 'eval' }, { split: 'holdout', purpose: 'eval' }]) {
    assert.equal(by(fixture({ cardOver: { summary, labelError: un } }).run(), 'label-error').status, 'fail', JSON.stringify(summary));
  }
});
