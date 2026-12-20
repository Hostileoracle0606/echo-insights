import assert from 'node:assert/strict';
import test from 'node:test';

import { makeWorld } from '../stages/gen/world.mjs';
import { aliasCases } from '../alias/cases.mjs';
import { validateAnchor } from './schema.mjs';
import { aliasDrafts, memoryDrafts, plant, recordConfirmations, selectBalanced } from './draft.mjs';

const FAMS = ['temporal_change', 'contradiction', 'distractor', 'ambiguity', 'unanswerable'];
// Stand-in for Gemini's wording: the fact statements and query intents themselves.
const writtenFor = (w) => ({
  turns: w.sessions.flatMap((s, i) => s.facts.map((f) => ({ session: i + 1, text: f.statement, factIds: [f.id] }))),
  queries: w.queries.map((q) => ({ id: q.id, text: q.intent })),
});
const worlds = Array.from({ length: 12 }, (_, i) => makeWorld({ seed: 40001 + i, split: 'anchor', families: FAMS }));
const memAll = worlds.flatMap((w) => memoryDrafts(w, writtenFor(w)));

test('memory drafts: answers come from the world, classes map from query families, every row can test the stale-only judge', () => {
  const classes = new Set(memAll.map((d) => d.verdictClass));
  assert.deepEqual([...classes].sort(), ['abstain', 'correct', 'stale']);
  for (const d of memAll) {
    const v = d.truth.value;
    assert.ok(v.stale_text || (v.expect_not_retrieved ?? []).length, `${d.id} needs stale text or a distractor (R18)`);
    assert.ok(d.history.length && d.ask);
  }
  const stale = memAll.find((d) => d.template === 'temporal_change.current');
  assert.ok(stale.truth.value.stale_text && stale.truth.value.expect_retrieved.length === 1);
  const abstain = memAll.find((d) => d.verdictClass === 'abstain');
  assert.deepEqual(abstain.truth.value.expect_retrieved, []);
  assert.ok(abstain.history.some((s) => s.turns.some((t) => t.includes('removed'))), 'the Remove action is in the history');
});

test('alias drafts: one per case, entities are the candidates, value follows the kind', () => {
  const w = worlds[0];
  const cases = aliasCases(w);
  const drafts = aliasDrafts(w, cases, { written: cases.map((c) => ({ id: c.id, text: `${c.short} ${c.intent}` })) });
  assert.equal(drafts.length, cases.length);
  for (const d of drafts) {
    const c = cases.find((x) => d.id.endsWith(x.id));
    assert.deepEqual(d.entities.map((e) => e.id).sort(), c.candidates.map((x) => x.id).sort());
    assert.equal(d.verdictClass, c.kind);
    assert.equal(d.truth.value.entityId, ['same', 'pick'].includes(c.kind) ? c.expect : null);
  }
});

test('selection is balanced and seeded', () => {
  const pick = selectBalanced(memAll, { memory: { correct: 5, stale: 5, abstain: 3 } }, 7);
  const count = (k) => pick.filter((d) => d.verdictClass === k).length;
  assert.deepEqual([count('correct'), count('stale'), count('abstain')], [5, 5, 3]);
  assert.deepEqual(pick.map((d) => d.id), selectBalanced(memAll, { memory: { correct: 5, stale: 5, abstain: 3 } }, 7).map((d) => d.id));
});

test('planting: about 10% get a wrong proposed answer, spread over classes; the key alone says which', () => {
  const items = selectBalanced(memAll, { memory: { correct: 10, stale: 10, abstain: 5 } }, 7);
  const { shown, key } = plant(items, { share: 0.1, seed: 3 });
  const planted = shown.filter((s) => key[s.id].planted);
  assert.equal(planted.length, Math.round(items.length * 0.1));
  for (const s of shown) assert.ok(!('planted' in s) && !('truth' in s), 'nothing on the page reveals the plant');
  for (const s of planted) assert.notDeepEqual(s.proposed, key[s.id].truth, `${s.id} planted answer must differ from the truth`);
  for (const s of shown.filter((x) => !key[x.id].planted)) assert.deepEqual(s.proposed, key[s.id].truth);
  for (const s of shown) assert.ok(typeof s.display === 'string' && s.display.length > 0);
});

test('recording: refused below 90% planted caught; on pass only non-planted yes rows enter, valid for the schema', () => {
  const items = selectBalanced(memAll, { memory: { correct: 10, stale: 10, abstain: 5 } }, 7);
  const { shown, key } = plant(items, { share: 0.1, seed: 3 });
  const yesAll = Object.fromEntries(shown.map((s) => [s.id, { verdict: 'yes' }]));
  const lazy = recordConfirmations({ shown, key, verdicts: yesAll, now: '2026-12-10T12:00:00Z' });
  assert.equal(lazy.refused, true);
  assert.equal(lazy.rows.length, 0);

  const careful = Object.fromEntries(shown.map((s) => [s.id, { verdict: key[s.id].planted ? 'no' : 'yes' }]));
  const firstNon = shown.find((s) => !key[s.id].planted);
  careful[firstNon.id] = { verdict: 'no', note: 'the wording is off' };
  const out = recordConfirmations({ shown, key, verdicts: careful, now: '2026-12-10T12:00:00Z' });
  assert.equal(out.refused, false);
  assert.equal(out.caught, out.plantedTotal);
  assert.deepEqual(out.rejected.map((r) => r.id), [firstNon.id]);
  assert.equal(out.rows.length, shown.length - out.plantedTotal - 1);
  assert.ok(out.rows.every((r) => r.author === 'owner-confirmed' && r.draft.labels === 'code' && r.draft.text === 'gemini-2.5-flash'));
  assert.deepEqual(validateAnchor(out.rows, { now: Date.parse('2026-12-11T00:00:00Z') }).filter((e) => !/balance|share|target/.test(e)), []);
});

test('recording refuses a batch with unanswered items', () => {
  const items = selectBalanced(memAll, { memory: { correct: 4, stale: 4, abstain: 2 } }, 7);
  const { shown, key } = plant(items, { share: 0.1, seed: 3 });
  assert.throws(() => recordConfirmations({ shown, key, verdicts: {}, now: '2026-12-10T12:00:00Z' }), /unanswered/);
});
