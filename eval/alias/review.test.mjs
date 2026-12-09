import assert from 'node:assert/strict';
import test from 'node:test';

import { makeWorld } from '../stages/gen/world.mjs';
import { aliasCases } from './cases.mjs';
import { adjudicationBatches, labelReviewBatches } from './review.mjs';

const rows = Array.from({ length: 30 }, (_, i) => aliasCases(makeWorld({ seed: 10001 + i, split: 'val' })))
  .flat().map((c) => ({ ...c, text: `${c.short} said hello.` }));
// The judge disagreed only on ambiguous rows.
const disagreements = { rows: rows.filter((r) => r.kind === 'ambiguous').slice(0, 30).map((r) => ({ id: r.id, verdict: 'unclear', reason: 'stub' })) };

test('label-error review (R28a) samples all kept cases in proportion to kind, not the disagreements', () => {
  const batches = labelReviewBatches(rows, { batches: 4 });
  assert.equal(batches.length, 4);
  const all = batches.flat();
  assert.equal(all.length, 200);
  assert.equal(new Set(all.map((s) => s.queryId)).size, 200, 'batches never overlap');
  const disIds = new Set(disagreements.rows.map((d) => d.id));
  assert.ok(all.filter((s) => !disIds.has(s.queryId)).length > 150, 'mostly rows the judge agreed on');
  for (const k of ['same', 'pick', 'new', 'ambiguous']) {
    const n = batches[0].filter((s) => s.family === k).length;
    assert.ok(n >= 12 && n <= 13, `${k}: ${n} of 50`);
  }
});

test('adjudication queue (R28b) is exactly the disagreements and is labelled as such', () => {
  const batches = adjudicationBatches(rows, disagreements);
  const ids = batches.flat().map((s) => s.queryId).sort();
  assert.deepEqual(ids, disagreements.rows.map((d) => d.id).sort());
  for (const s of batches.flat()) assert.match(s.intent, /judge said unclear/);
});
