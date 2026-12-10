import assert from 'node:assert/strict';
import test from 'node:test';
import { mkdtempSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import { balance, loadAnchor, validateAnchor } from './schema.mjs';
import { interAnnotator, sampleForSecond } from './agreement.mjs';

const MEM = ['correct', 'stale', 'abstain'];
const ALIAS = ['same', 'pick', 'new', 'ambiguous'];

function memRow(i, verdictClass, extra = {}) {
  return {
    id: `m${i}`, kind: 'memory', verdictClass, author: 'human', writtenAt: '2026-12-01T10:00:00Z',
    history: [{ session: 1, turns: ['Mira Voss moved to Lisbon.'] }],
    ask: 'Where does Mira live?',
    labels: [{ by: 'owner', verdictClass, value: { expect_retrieved: ['Mira Voss'] } }],
    resolved: { verdictClass, value: { expect_retrieved: ['Mira Voss'] } }, ...extra,
  };
}
const valueFor = (c) => ({ entityId: c === 'same' || c === 'pick' ? 'e1' : null });
function aliasRow(i, verdictClass, extra = {}) {
  return {
    id: `a${i}`, kind: 'alias', verdictClass, author: 'human', writtenAt: '2026-12-01T10:00:00Z',
    history: [{ session: 1, turns: ['Talked with Dana about the launch.'] }],
    entities: [{ id: 'e1', name: 'Dana Orlov' }],
    ask: 'Is Dana the same as D. Orlov?',
    labels: [{ by: 'owner', verdictClass, value: valueFor(verdictClass) }],
    resolved: { verdictClass, value: valueFor(verdictClass) }, ...extra,
  };
}
const balancedMemory = (n) => Array.from({ length: n }, (_, i) => memRow(i, MEM[i % 3]));
const balancedAlias = (n) => Array.from({ length: n }, (_, i) => aliasRow(i, ALIAS[i % 4]));

test('accepts a balanced fixture', () => {
  assert.deepEqual(validateAnchor([...balancedMemory(60), ...balancedAlias(60)]), []);
});

test('owner-confirmed rows need their draft provenance', () => {
  const ok = validateAnchor([memRow(1, 'correct', { author: 'owner-confirmed', draft: { labels: 'code', text: 'gemini-2.5-flash' } })]);
  assert.deepEqual(ok.filter((e) => /author|draft/.test(e)), []);
  const bare = validateAnchor([memRow(1, 'correct', { author: 'owner-confirmed' })]);
  assert.ok(bare.some((e) => /draft/.test(e)));
  const modelLabels = validateAnchor([memRow(1, 'correct', { author: 'owner-confirmed', draft: { labels: 'gemini', text: 'gemini-2.5-flash' } })]);
  assert.ok(modelLabels.some((e) => /labels must be 'code'/.test(e)));
});

test('rejects a row without author human', () => {
  const errs = validateAnchor([memRow(1, 'correct', { author: 'model' })]);
  assert.ok(errs.some((e) => /author/.test(e)));
});

test('rejects a duplicate id', () => {
  const errs = validateAnchor([memRow(1, 'correct'), memRow(1, 'stale')]);
  assert.ok(errs.some((e) => /duplicate/.test(e)));
});

test('rejects a row with no owner label', () => {
  const errs = validateAnchor([memRow(1, 'correct', { labels: [{ by: 'second', verdictClass: 'correct', value: { expect_retrieved: ['x'] } }] })]);
  assert.ok(errs.some((e) => /owner/.test(e)));
});

test('rejects an alias entityId that is not one of its declared entities', () => {
  const errs = validateAnchor([aliasRow(1, 'same', { labels: [{ by: 'owner', verdictClass: 'same', value: { entityId: 'zzz' } }] })]);
  assert.ok(errs.some((e) => /entityId/.test(e)));
});

test('rejects an alias row with no declared entities', () => {
  const r = aliasRow(1, 'same');
  delete r.entities;
  assert.ok(validateAnchor([r]).some((e) => /entities/.test(e)));
});

test('rejects a verdictClass from the other kind', () => {
  assert.ok(validateAnchor([memRow(1, 'same')]).some((e) => /verdictClass/.test(e)));
});

test('flags 60 memory rows with 50 correct', () => {
  const rows = Array.from({ length: 60 }, (_, i) => memRow(i, i < 50 ? 'correct' : MEM[1 + (i % 2)]));
  const errs = validateAnchor(rows);
  assert.ok(errs.some((e) => /correct/.test(e) && /balance/.test(e)));
  assert.ok(Math.abs(balance(rows, 'memory').correct - 50 / 60) < 1e-9);
});

test('does not check balance below 30 rows of a kind', () => {
  const rows = Array.from({ length: 29 }, (_, i) => memRow(i, 'correct'));
  assert.deepEqual(validateAnchor(rows), []);
});

test('loadAnchor reads jsonl and an empty file is no rows', () => {
  const dir = mkdtempSync(join(tmpdir(), 'anchor-'));
  const p = join(dir, 'a.jsonl');
  writeFileSync(p, '');
  assert.deepEqual(loadAnchor(p), []);
  writeFileSync(p, `${JSON.stringify(memRow(1, 'correct'))}\n\n${JSON.stringify(memRow(2, 'stale'))}\n`);
  assert.equal(loadAnchor(p).length, 2);
});

test('sampleForSecond is seeded and returns 40 distinct ids', () => {
  const rows = [...balancedMemory(60), ...balancedAlias(60)];
  const a = sampleForSecond(rows, { n: 40, seed: 7 });
  assert.deepEqual(a, sampleForSecond(rows, { n: 40, seed: 7 }));
  assert.equal(new Set(a).size, 40);
  assert.notDeepEqual(a, sampleForSecond(rows, { n: 40, seed: 8 }));
  const ids = new Set(rows.map((r) => r.id));
  assert.ok(a.every((id) => ids.has(id)));
});

test('interAnnotator on 10 rows with 8 agreeing', () => {
  const rows = Array.from({ length: 10 }, (_, i) => {
    const second = { expect_retrieved: ['Mira Voss'] };
    const secondClass = i < 8 ? 'correct' : 'stale';
    return memRow(i, 'correct', { labels: [{ by: 'owner', verdictClass: 'correct', value: { expect_retrieved: ['Mira Voss'] } }, { by: 'second', verdictClass: secondClass, value: second }] });
  });
  const r = interAnnotator(rows);
  assert.equal(r.rawAgreement, 0.8);
  assert.equal(r.valueAgreement, 1);
  assert.equal(r.n, 10);
  assert.deepEqual(r.disagreements, ['m8', 'm9']);
  assert.ok(Number.isFinite(r.kappa));
});

test('interAnnotator ignores rows without a second label', () => {
  const r = interAnnotator([memRow(1, 'correct')]);
  assert.equal(r.n, 0);
});

test('owner new vs second ambiguous is a disagreement', () => {
  const r = aliasRow(1, 'new', { labels: [
    { by: 'owner', verdictClass: 'new', value: { entityId: null } },
    { by: 'second', verdictClass: 'ambiguous', value: { entityId: null } },
  ], resolved: { verdictClass: 'ambiguous', value: { entityId: null } } });
  const a = interAnnotator([r]);
  assert.equal(a.rawAgreement, 0);
  assert.deepEqual(a.disagreements, ['a1']);
  assert.equal(a.valueAgreement, 1);
});

test('differently worded memory values with the same verdict agree', () => {
  const r = memRow(1, 'correct', { labels: [
    { by: 'owner', verdictClass: 'correct', value: { expect_retrieved: ['Mira Voss'] } },
    { by: 'second', verdictClass: 'correct', value: { expect_retrieved: ['Mira'] } },
  ] });
  const a = interAnnotator([r]);
  assert.equal(a.rawAgreement, 1);
  assert.equal(a.valueAgreement, 0);
});

test('every label needs a verdictClass of the row kind', () => {
  const r = memRow(1, 'correct');
  delete r.labels[0].verdictClass;
  assert.ok(validateAnchor([r]).some((e) => /verdictClass/.test(e)));
  assert.ok(validateAnchor([memRow(2, 'correct', { labels: [{ by: 'owner', verdictClass: 'same', value: { expect_retrieved: ['x'] } }] })]).some((e) => /verdictClass/.test(e)));
});

test('resolved must be a valid label, not true', () => {
  assert.ok(validateAnchor([memRow(1, 'correct', { resolved: true })]).some((e) => /resolved/.test(e)));
  assert.ok(validateAnchor([memRow(1, 'correct', { resolved: null })]).some((e) => /resolved/.test(e)));
  assert.ok(validateAnchor([memRow(1, 'correct', { resolved: { verdictClass: 'correct', value: {} } })]).some((e) => /resolved/.test(e)));
});

test('resolved equals the owner verdict when there is no second label or they agree', () => {
  assert.ok(validateAnchor([memRow(1, 'correct', { resolved: { verdictClass: 'stale', value: { expect_retrieved: ['x'] } } })]).some((e) => /resolved.verdictClass must equal/.test(e)));
  const both = (resolvedClass) => memRow(2, 'correct', {
    labels: [
      { by: 'owner', verdictClass: 'correct', value: { expect_retrieved: ['x'] } },
      { by: 'second', verdictClass: 'correct', value: { expect_retrieved: ['x'] } },
    ],
    resolved: { verdictClass: resolvedClass, value: { expect_retrieved: ['x'] } },
  });
  assert.deepEqual(validateAnchor([both('correct')]), []);
  assert.ok(validateAnchor([both('abstain')]).some((e) => /resolved.verdictClass must equal/.test(e)));
});

test('on disagreement resolved may pick either class but must be valid', () => {
  const dis = (resolved) => memRow(3, 'correct', {
    labels: [
      { by: 'owner', verdictClass: 'correct', value: { expect_retrieved: ['x'] } },
      { by: 'second', verdictClass: 'stale', value: { expect_retrieved: ['x'] } },
    ],
    resolved,
  });
  assert.deepEqual(validateAnchor([dis({ verdictClass: 'stale', value: { expect_retrieved: ['x'] } })]), []);
  assert.ok(validateAnchor([dis(null)]).some((e) => /resolved/.test(e)));
});

test('B2: writtenAt must be a full ISO timestamp and not in the future, both when validated and when loaded', () => {
  const now = Date.parse('2026-12-09T00:00:00Z');
  for (const bad of ['2026-12-01', 'Dec 1 2026', '2026-12-01T10:00:00', '2027-01-01T00:00:00Z']) {
    const errs = validateAnchor([memRow(1, 'correct', { writtenAt: bad })], { now });
    assert.ok(errs.some((e) => /writtenAt/.test(e)), `${bad}: ${errs.join('; ')}`);
    const dir = mkdtempSync(join(tmpdir(), 'anchor-'));
    writeFileSync(join(dir, 'a.jsonl'), `${JSON.stringify(memRow(1, 'correct', { writtenAt: bad }))}\n`);
    assert.throws(() => loadAnchor(join(dir, 'a.jsonl'), { now }), /writtenAt/, bad);
  }
  for (const good of ['2026-12-01T10:00:00Z', '2026-12-01T10:00:00.123+01:00', '2026-12-01T10:00Z']) {
    assert.deepEqual(validateAnchor([memRow(1, 'correct', { writtenAt: good })], { now }), [], good);
  }
});
