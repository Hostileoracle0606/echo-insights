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

import { mkdtempSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import { writeQueues } from './review.mjs';

test('A1/A4: every label-error and adjudication batch is stamped with manifest.version and has its own page', () => {
  const dir = mkdtempSync(join(tmpdir(), 'alias-q-'));
  writeFileSync(join(dir, 'cases.jsonl'), rows.map((r) => JSON.stringify(r)).join('\n'));
  writeFileSync(join(dir, 'manifest.json'), JSON.stringify({ version: 'val@0123456789ab' }));
  writeFileSync(join(dir, 'disagreements.json'), JSON.stringify({ rows: rows.slice(0, 120).map((r) => ({ id: r.id, verdict: 'unclear', reason: 'stub' })) }));
  const q = writeQueues(dir);
  assert.equal(q.label.length, 4);
  const files = readdirSync(dir);
  const manifest = JSON.parse(readFileSync(join(dir, 'manifest.json'), 'utf8'));
  for (let n = 1; n <= 4; n += 1) {
    const doc = JSON.parse(readFileSync(join(dir, `review-sample-batch${n}.json`), 'utf8'));
    assert.equal(doc.version, 'val@0123456789ab');
    assert.equal(doc.items.length, 50);
    assert.ok(files.includes(`review-batch${n}.html`), `page for review batch ${n}`);
    for (const s of doc.items) assert.ok(readFileSync(join(dir, `review-batch${n}.html`), 'utf8').includes(s.queryId));
  }
  assert.ok(manifest.adjudicationQueue.batches.length >= 2);
  manifest.adjudicationQueue.batches.forEach((b, i) => {
    assert.equal(JSON.parse(readFileSync(join(dir, b), 'utf8')).version, 'val@0123456789ab');
    assert.ok(files.includes(`adjudication-batch${i + 1}.html`), `page for adjudication batch ${i + 1}`);
  });
  assert.deepEqual(manifest.labelReview.pages, ['review-batch1.html', 'review-batch2.html', 'review-batch3.html', 'review-batch4.html']);
});
