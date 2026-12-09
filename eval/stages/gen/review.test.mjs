import assert from 'node:assert/strict';
import test from 'node:test';

import { recordReview, reviewPage, reviewSample } from './review.mjs';
import { makeWorld } from './world.mjs';

// Records shaped like worlds.jsonl, with trivially "written" text.
const records = Array.from({ length: 40 }, (_, i) => {
  const world = makeWorld({ seed: 20001 + i, split: 'test' });
  return {
    world,
    written: {
      turns: world.sessions.flatMap((s, j) => (s.facts.length ? [{ session: j + 1, text: s.facts.map((f) => f.statement).join(' '), factIds: s.facts.map((f) => f.id) }] : [])),
      queries: world.queries.map((q) => ({ id: q.id, text: q.intent })),
    },
  };
});

test('the sample has at most 10 items per family and is deterministic per seed', () => {
  const a = reviewSample(records, { perFamily: 10, seed: 1 });
  const b = reviewSample(records, { perFamily: 10, seed: 1 });
  assert.deepEqual(a, b);
  const perFamily = {};
  for (const item of a) perFamily[item.family] = (perFamily[item.family] ?? 0) + 1;
  for (const n of Object.values(perFamily)) assert.ok(n <= 10);
  assert.notDeepEqual(reviewSample(records, { perFamily: 10, seed: 2 }).map((x) => x.queryId), a.map((x) => x.queryId));
});

test('each sampled item shows the conversation, the question, and the gold labels by name', () => {
  const [item] = reviewSample(records, { perFamily: 1, seed: 1 });
  assert.ok(item.turns.length > 0 && item.question && item.answer);
  for (const g of item.gold) assert.ok(typeof g.name === 'string' && g.name.length > 0);
});

test('recordReview tallies per family and rejects ids outside the sample', () => {
  const sample = reviewSample(records, { perFamily: 2, seed: 1 });
  const verdicts = Object.fromEntries(sample.map((s, i) => [s.queryId, { verdict: i === 0 ? 'wrong' : 'ok', note: '' }]));
  const out = recordReview(sample, verdicts);
  assert.equal(out.wrongIds.length, 1);
  const totals = Object.values(out.perFamily).reduce((n, f) => n + f.of, 0);
  assert.equal(totals, sample.length);
  assert.throws(() => recordReview(sample, { ...verdicts, 'not-in-sample': { verdict: 'ok' } }), /not in the sample/);
  assert.throws(() => recordReview(sample, { [sample[0].queryId]: { verdict: 'maybe' } }), /verdict/);
});

test('the review page embeds the sample and is labelled synthetic', () => {
  const html = reviewPage(reviewSample(records, { perFamily: 1, seed: 1 }));
  assert.match(html, /synthetic/i);
  assert.match(html, /<script>/);
  assert.ok(!html.includes('</script><script'), 'sample JSON cannot break out of its script tag');
});

import { proportionalSample } from './review.mjs';

function sizedRecords(sizes) {
  return Object.entries(sizes).map(([family, n], r) => ({
    world: {
      id: `w${r}`, finalGraph: { entities: [{ id: 'e', name: 'E' }] },
      queries: Array.from({ length: n }, (_, i) => ({ id: `${family}-${i}`, family, intent: 'i', answer: 'a', answerable: true, gold: [{ entityId: 'e', relevance: 2 }] })),
    },
    written: { turns: [{ session: 1, text: 't' }], queries: Array.from({ length: n }, (_, i) => ({ id: `${family}-${i}`, text: 'q' })) },
  }));
}

test('proportionalSample allocates a batch of 50 by kept counts, seeded, batches disjoint', () => {
  const recs = sizedRecords({ big: 90, small: 10 });
  const s = proportionalSample(recs, { batch: 50, seed: 7 });
  const count = (sample, f) => sample.filter((x) => x.family === f).length;
  assert.equal(s.length, 50);
  assert.equal(count(s, 'big'), 45);
  assert.equal(count(s, 'small'), 5);
  assert.deepEqual(s, proportionalSample(recs, { batch: 50, seed: 7 }));
  const s2 = proportionalSample(recs, { batch: 50, seed: 7, index: 2 });
  const ids1 = new Set(s.map((x) => x.queryId));
  assert.ok(s2.every((x) => !ids1.has(x.queryId)));
});

test('proportionalSample gives every family present at least one item', () => {
  const s = proportionalSample(sizedRecords({ big: 1000, tiny: 2 }), { batch: 50, seed: 1 });
  assert.ok(s.some((x) => x.family === 'tiny'));
  assert.equal(s.length, 50);
});

test('proportionalSample never samples removed queries and allocates on kept counts', () => {
  const recs = sizedRecords({ big: 50, small: 50 });
  const exclude = Array.from({ length: 40 }, (_, i) => `big-${i}`);
  const s = proportionalSample(recs, { batch: 50, seed: 3, exclude });
  assert.ok(s.every((x) => !exclude.includes(x.queryId)));
  assert.equal(s.filter((x) => x.family === 'big').length, 8); // 10 of 60 kept: 8.3 of 50
  assert.equal(s.filter((x) => x.family === 'small').length, 42);
});

import { applyReview, batchDoc } from './review.mjs';

test('A1: a batch file carries the version it was sampled from, and record refuses another version', () => {
  const recs = sizedRecords({ big: 90, small: 10 });
  const items = proportionalSample(recs, { batch: 50, seed: 1, index: 1 });
  const doc = batchDoc('test@aaaaaaaaaaaa', items);
  assert.equal(doc.version, 'test@aaaaaaaaaaaa');
  const verdicts = Object.fromEntries(items.map((s) => [s.queryId, { verdict: 'ok' }]));
  const ok = applyReview({ version: 'test@aaaaaaaaaaaa' }, doc, verdicts, { batch: '1' });
  assert.equal(ok.manifest.review.version, 'test@aaaaaaaaaaaa');
  assert.equal(ok.manifest.review.sampled, 50);
  assert.throws(() => applyReview({ version: 'test@bbbbbbbbbbbb' }, doc, verdicts, { batch: '1' }), /sampled from test@aaaaaaaaaaaa, but this split is now test@bbbbbbbbbbbb/);
  assert.throws(() => applyReview({ version: 'test@aaaaaaaaaaaa' }, items, verdicts, { batch: '1' }), /no version stamp/, 'a legacy unstamped array is refused');
  assert.throws(() => applyReview(ok.manifest, doc, verdicts, { batch: '1' }), /already recorded/);
  assert.throws(() => batchDoc(undefined, items), /no version/);
});
