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
    labels: [{ by: 'owner', value: { expect_retrieved: ['Mira Voss'] } }],
    resolved: true, ...extra,
  };
}
function aliasRow(i, verdictClass, extra = {}) {
  return {
    id: `a${i}`, kind: 'alias', verdictClass, author: 'human', writtenAt: '2026-12-01T10:00:00Z',
    history: [{ session: 1, turns: ['Talked with Dana about the launch.'] }],
    entities: [{ id: 'e1', name: 'Dana Orlov' }],
    ask: 'Is Dana the same as D. Orlov?',
    labels: [{ by: 'owner', value: { entityId: 'e1' } }],
    resolved: true, ...extra,
  };
}
const balancedMemory = (n) => Array.from({ length: n }, (_, i) => memRow(i, MEM[i % 3]));
const balancedAlias = (n) => Array.from({ length: n }, (_, i) => aliasRow(i, ALIAS[i % 4]));

test('accepts a balanced fixture', () => {
  assert.deepEqual(validateAnchor([...balancedMemory(60), ...balancedAlias(60)]), []);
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
  const errs = validateAnchor([memRow(1, 'correct', { labels: [{ by: 'second', value: { expect_retrieved: ['x'] } }] })]);
  assert.ok(errs.some((e) => /owner/.test(e)));
});

test('rejects an alias entityId that is not one of its declared entities', () => {
  const errs = validateAnchor([aliasRow(1, 'same', { labels: [{ by: 'owner', value: { entityId: 'zzz' } }] })]);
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
    const second = i < 8 ? { expect_retrieved: ['Mira Voss'] } : { expect_retrieved: ['Someone Else'] };
    return memRow(i, 'correct', { labels: [{ by: 'owner', value: { expect_retrieved: ['Mira Voss'] } }, { by: 'second', value: second }] });
  });
  const r = interAnnotator(rows);
  assert.equal(r.rawAgreement, 0.8);
  assert.equal(r.n, 10);
  assert.deepEqual(r.disagreements, ['m8', 'm9']);
  assert.ok(Number.isFinite(r.kappa));
});

test('interAnnotator ignores rows without a second label', () => {
  const r = interAnnotator([memRow(1, 'correct')]);
  assert.equal(r.n, 0);
});
