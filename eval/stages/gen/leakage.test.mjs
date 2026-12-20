import assert from 'node:assert/strict';
import test from 'node:test';

import { dedupe, jaccard, leakageReport, normalize, shared8gram } from './leakage.mjs';

test('normalize lowercases, strips accents and punctuation', () => {
  assert.equal(normalize('Où est   Noël, l’ami?'), 'ou est noel l ami');
});

test('near-duplicates (Jaccard >= 0.8) are flagged across splits, for turns and questions', () => {
  const report = leakageReport(
    [{ id: 't1', kind: 'turn', text: 'My sister Ilse just moved to Saltcote last week' }],
    [{ id: 'o1', kind: 'turn', text: 'my sister ilse just moved to saltcote last week!' }],
  );
  assert.equal(report.length, 1);
  assert.equal(report[0].reason, 'near-duplicate');
  assert.ok(jaccard('a b c d', 'a b c e') < 0.8);
});

test('a shared 8-word sequence is flagged between questions, not between turns', () => {
  const eight = 'where does she live now that she has';
  assert.equal(shared8gram(`so ${eight} moved`, `hey ${eight} left`), true);
  const q = leakageReport([{ id: 'q1', kind: 'query', text: `so ${eight} moved` }], [{ id: 'q2', kind: 'query', text: `hey ${eight} left town for good` }]);
  assert.deepEqual(q.map((r) => r.reason), ['shared 8-gram']);
  const t = leakageReport([{ id: 't1', kind: 'turn', text: `so ${eight} moved` }], [{ id: 't2', kind: 'turn', text: `hey ${eight} left town for good` }]);
  assert.deepEqual(t, []);
});

test('dedupe keeps the first of near-identical items within a split', () => {
  const kept = dedupe([
    { id: 'a', kind: 'query', text: 'Where did Kiran grow up?' },
    { id: 'b', kind: 'query', text: 'where did kiran grow up' },
    { id: 'c', kind: 'query', text: 'What does Hamish do for work?' },
  ]);
  assert.deepEqual(kept.map((x) => x.id), ['a', 'c']);
});

// --- Task 7: held-out sets ---
import { mkdtempSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { heldOutItems, leakageByTemplate, nameCollisions } from './leakage.mjs';

function fixture() {
  const dir = mkdtempSync(join(tmpdir(), 'heldout-'));
  writeFileSync(join(dir, 'a.json'), JSON.stringify({
    id: 'scn-a', category: 'continuity',
    sessions: [{ turns: ["I've been training for the Ridgeline half marathon with my running coach, Tobias Wren."] }],
    probes: [{ ask: 'What did my coach say about my injury after the long run last week?', expect_retrieved: ['Tobias Wren'] }],
  }));
  const anchor = join(dir, 'anchor.jsonl');
  writeFileSync(anchor, `${JSON.stringify({
    id: 'h1', kind: 'alias', verdictClass: 'same', author: 'human', writtenAt: '2026-01-01',
    history: [{ session: 1, turns: ['Met Priya Raman at the pottery class.'] }], ask: 'Is Priya the one from pottery?',
    entities: [{ id: 'e1', name: 'Priya Raman' }],
  })}\n`);
  return { memoryScenariosDir: dir, anchorPath: anchor };
}

test('heldOutItems lists scenario turns, probes, anchor turns and asks, with full names', () => {
  const items = heldOutItems(fixture());
  const byKind = (k) => items.filter((i) => i.kind === k).length;
  assert.equal(byKind('turn'), 2);
  assert.equal(byKind('query'), 2);
  assert.ok(items.some((i) => i.names.includes('Tobias Wren')));
  assert.ok(items.some((i) => i.names.includes('Priya Raman')));
});

test('an 8-gram shared with a memory-scenario probe is leakage', () => {
  const held = heldOutItems(fixture());
  const report = leakageReport(
    [{ id: 'q9', kind: 'query', text: 'Remind me what my coach said about my injury after the long run last week' }], held);
  assert.deepEqual(report.map((r) => [r.testId, r.reason]), [['q9', 'shared 8-gram']]);
});

test('an anchor case reusing a full name from a generated world is a collision; a shared first name is not', () => {
  const held = heldOutItems(fixture());
  const c = nameCollisions([
    { id: 'w1', names: ['priya raman', 'Hamish Doyle'] },
    { id: 'w2', names: ['Priya Okafor'] },
  ], held);
  assert.deepEqual(c.map((x) => [x.testId, x.name]), [['w1', 'priya raman']]);
  assert.match(c[0].otherId, /h1/);
});

test('leakageByTemplate counts collisions per query template', () => {
  const records = [{ world: { queries: [
    { id: 'q1', template: 'paraphrase.indirect' }, { id: 'q2', template: 'paraphrase.indirect' }, { id: 'q3', template: 'temporal_change.current' },
  ] } }];
  const report = [
    { testId: 'q1', otherId: 'x', reason: 'shared 8-gram' }, { testId: 'q1', otherId: 'y', reason: 'near-duplicate' },
    { testId: 'q2', otherId: 'x', reason: 'shared 8-gram' }, { testId: 'q3', otherId: 'z', reason: 'near-duplicate' },
    { testId: 'w1-t1', otherId: 'z', reason: 'near-duplicate' },
  ];
  assert.deepEqual(leakageByTemplate(report, records), { 'paraphrase.indirect': 3, 'temporal_change.current': 1 });
});

import { duplicateReport } from './leakage.mjs';

test('C3: duplicateReport counts exact and near-duplicate (Jaccard >= 0.8) items within one split', () => {
  const items = [
    { id: 'a', text: 'Felix fixed the gate on Saturday morning before lunch with his brother' },
    { id: 'b', text: 'felix FIXED the gate, on Saturday morning before lunch with his brother!' },
    { id: 'c', text: 'Felix fixed the gate on Saturday morning before lunch with his sister' },
    { id: 'd', text: 'Mira is learning to bake sourdough bread at home' },
  ];
  const r = duplicateReport(items);
  assert.deepEqual(r.duplicates.map((d) => [d.id, d.of, d.reason]), [['b', 'a', 'exact'], ['c', 'a', 'near-duplicate']]);
  assert.equal(r.share, 0.5);
  assert.equal(duplicateReport([]).share, 0);
});
