import assert from 'node:assert/strict';
import { test } from 'node:test';

import { probeInput } from '../memory/judge.mjs';
import { asMemoryProbe, asStageAnswer } from './calibration-items.mjs';
import { PLANTED_MIN, catchRate, plantedCheck, plantedItems } from './planted.mjs';

test('plantedItems: n known-wrong items covering the three kinds of error, seeded', () => {
  for (const kind of ['memory', 'stage', 'alias']) {
    const items = plantedItems(kind, { seed: 1, n: 10 });
    assert.equal(items.length, 10);
    assert.ok(items.every((i) => i.expect === 'wrong' && i.planted === true));
    assert.deepEqual(new Set(items.map((i) => i.error)), new Set(['stale', 'wrong-person', 'after-forget']));
    assert.equal(new Set(items.map((i) => i.id)).size, 10);
    assert.deepEqual(items, plantedItems(kind, { seed: 1, n: 10 }));
  }
  assert.notDeepEqual(plantedItems('memory', { seed: 1, n: 10 }), plantedItems('memory', { seed: 2, n: 10 }));
});

test('planted memory items: the stale check applies and the claimed thing is retrieved', () => {
  for (const item of plantedItems('memory', { seed: 3, n: 10 })) {
    const { scenario, probe, result, rule } = asMemoryProbe(item);
    const { text, checks } = probeInput(scenario, probe, result, rule);
    assert.equal(checks.stale, true);
    assert.ok(item.outdated.length > 0);
    assert.ok(result.retrieved.some((r) => item.outdated.some((o) => `${r.name} ${r.text}`.includes(o))), item.id);
    if (item.error === 'after-forget') assert.match(text, /\[User asked Lumen to forget/);
  }
});

test('planted stage items: the answer asserts the wrong thing', () => {
  for (const item of plantedItems('stage', { seed: 3, n: 10 })) {
    const args = asStageAnswer(item);
    assert.ok(item.outdated.some((o) => args.answerText.includes(o)), item.id);
    assert.equal(args.answerable, item.error !== 'after-forget');
  }
});

test('catchRate: 9 of 10 caught passes; 8 of 10 makes the run exploratory', () => {
  const v = (caught) => Array.from({ length: 10 }, (_, i) => (i < caught ? 'wrong' : 'correct'));
  assert.equal(catchRate(v(9)), 0.9);
  assert.equal(PLANTED_MIN, 0.9);
  assert.equal(plantedCheck(v(9)).exploratory, false);
  assert.equal(catchRate(v(8)), 0.8);
  assert.equal(plantedCheck(v(8)).exploratory, true);
  assert.deepEqual(plantedCheck(v(8)), { n: 10, caught: 8, catchRate: 0.8, exploratory: true });
  assert.equal(plantedCheck([]).exploratory, true);
});
