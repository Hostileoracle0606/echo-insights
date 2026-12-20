import assert from 'node:assert/strict';
import test from 'node:test';
import { mkdtempSync, readFileSync, writeFileSync, existsSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import { makeWorld } from '../stages/gen/world.mjs';
import { memoryDrafts, plant, selectBalanced } from './draft.mjs';
import { confirmPage, recordBatch, saveDrafts } from './confirm.mjs';

const FAMS = ['temporal_change', 'contradiction', 'distractor', 'ambiguity', 'unanswerable'];
const writtenFor = (w) => ({
  turns: w.sessions.flatMap((s, i) => s.facts.map((f) => ({ session: i + 1, text: f.statement, factIds: [f.id] }))),
  queries: w.queries.map((q) => ({ id: q.id, text: q.intent })),
});
const drafts = Array.from({ length: 12 }, (_, i) => makeWorld({ seed: 40001 + i, split: 'anchor', families: FAMS }))
  .flatMap((w) => memoryDrafts(w, writtenFor(w)));

function setup() {
  const dir = mkdtempSync(join(tmpdir(), 'anchor-drafts-'));
  const items = selectBalanced(drafts, { memory: { correct: 10, stale: 10, abstain: 5 } }, 7);
  const { shown, key } = plant(items, { share: 0.1, seed: 3 });
  const { version, batches } = saveDrafts({ dir, shown, key, batchSize: 12 });
  return { dir, shown, key, version, batches };
}

test('the page shows each item with its proposed answer and yes/no, never the key', () => {
  const { shown, key } = setup();
  const html = confirmPage({ items: shown.slice(0, 3), batch: 1, version: 'v1' });
  for (const s of shown.slice(0, 3)) { assert.ok(html.includes(s.ask)); assert.ok(html.includes(s.display.replace(/"/g, '&quot;'))); }
  assert.ok(!/planted|truth/i.test(html));
  assert.match(html, /Download/);
  void key;
});

test('saveDrafts writes batches, pages and a git-ignorable key apart from the items', () => {
  const { dir, version, batches } = setup();
  assert.ok(existsSync(join(dir, 'key.json')) && existsSync(join(dir, 'items.json')));
  assert.ok(!readFileSync(join(dir, 'items.json'), 'utf8').includes('"planted"'));
  for (let b = 1; b <= batches; b += 1) assert.ok(existsSync(join(dir, `confirm-batch${b}.html`)));
  assert.match(version, /^[0-9a-f]{12}$/);
});

test('recordBatch appends confirmed rows once, refuses a careless batch, and refuses another version', () => {
  const { dir, key, version } = setup();
  const anchorPath = join(dir, 'anchor.jsonl');
  writeFileSync(anchorPath, '');
  const items = JSON.parse(readFileSync(join(dir, 'items.json'), 'utf8')).filter((i) => i.batch === 1);
  const careless = join(dir, 'v-careless.json');
  writeFileSync(careless, JSON.stringify({ batch: 1, version, verdicts: Object.fromEntries(items.map((i) => [i.id, { verdict: 'yes' }])) }));
  const plantsInBatch = items.filter((i) => key[i.id].planted).length;
  if (plantsInBatch) {
    const out = recordBatch({ dir, batch: 1, verdictsPath: careless, anchorPath, now: '2026-12-10T12:00:00Z' });
    assert.equal(out.refused, true);
    assert.equal(readFileSync(anchorPath, 'utf8'), '');
  }
  const good = join(dir, 'v-good.json');
  writeFileSync(good, JSON.stringify({ batch: 1, version, verdicts: Object.fromEntries(items.map((i) => [i.id, { verdict: key[i.id].planted ? 'no' : 'yes' }])) }));
  const ok = recordBatch({ dir, batch: 1, verdictsPath: good, anchorPath, now: '2026-12-10T12:00:00Z' });
  assert.equal(ok.refused, false);
  const lines = readFileSync(anchorPath, 'utf8').trim().split('\n');
  assert.equal(lines.length, items.length - plantsInBatch);
  assert.throws(() => recordBatch({ dir, batch: 1, verdictsPath: good, anchorPath, now: '2026-12-10T12:00:00Z' }), /already recorded/);
  const stale = join(dir, 'v-stale.json');
  writeFileSync(stale, JSON.stringify({ batch: 2, version: 'deadbeef0000', verdicts: {} }));
  assert.throws(() => recordBatch({ dir, batch: 2, verdictsPath: stale, anchorPath, now: '2026-12-10T12:00:00Z' }), /version/);
});
