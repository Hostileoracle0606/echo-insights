import assert from 'node:assert/strict';
import test from 'node:test';

import { QUERIES_SYSTEM, SHAPES, queriesPrompt } from './prompts.mjs';
import { PHRASING_SETS } from './write.mjs';

const q = (id) => ({ id, intent: 'Ask how the thing the user is working on with their sister is going, without naming the project or the person.', avoidTerms: [] });

test('the query writer is told not to reuse stock question wording', () => {
  assert.match(QUERIES_SYSTEM, /stock/i);
  assert.match(QUERIES_SYSTEM, /working on with my/);
});

test('each question gets a deterministic, varied sentence-shape hint', () => {
  const a = queriesPrompt([q('train-0001-q1')], 'style', [], 0, 'train');
  assert.equal(a, queriesPrompt([q('train-0001-q1')], 'style', [], 0, 'train'));
  const shapes = new Set(Array.from({ length: 40 }, (_, i) => queriesPrompt([q(`train-${i}-q1`)], 'style', [], 0, 'train').match(/shape: ([^\n]*)/)?.[1]));
  assert.ok(shapes.size >= 5, `only ${shapes.size} distinct shapes`);
  assert.ok(!shapes.has(undefined));
});

const splits = Object.keys(PHRASING_SETS);

test('shape pools are disjoint across splits, including their quoted openings', () => {
  assert.deepEqual(Object.keys(SHAPES).sort(), splits.slice().sort());
  const quoted = (x) => x.match(/"[^"]+"/g) ?? [];
  for (const a of splits) for (const b of splits) {
    if (a >= b) continue;
    assert.deepEqual(SHAPES[a].filter((x) => SHAPES[b].includes(x)), [], `${a}/${b} share a shape`);
    const qb = SHAPES[b].flatMap(quoted);
    assert.deepEqual(SHAPES[a].flatMap(quoted).filter((x) => qb.includes(x)), [], `${a}/${b} share a quoted opening`);
  }
});

test('a split never gets another split\'s style as a shape, and its shapes avoid length or form rules of other styles', () => {
  for (const split of splits) {
    const others = splits.filter((s) => s !== split).flatMap((s) => PHRASING_SETS[s]);
    for (const shape of SHAPES[split]) assert.ok(!others.includes(shape) && !PHRASING_SETS[split].includes(shape), shape);
  }
  // val style is "under ten words": no val shape asks for two sentences or a longer thought
  assert.ok(SHAPES.val.every((x) => !/two|sentences|clause|longer/i.test(x)));
  // test style is "indirectly, as a statement": no test shape demands a direct ask-first form
  assert.ok(SHAPES.test.every((x) => !/under fifteen|two short sentences/i.test(x)));
});

test('prompts show only the split\'s own shapes, and none when the split is unknown', () => {
  for (const split of splits) {
    const prompt = queriesPrompt([q('x-1')], 'style', [], 0, split);
    const others = splits.filter((s) => s !== split).flatMap((s) => SHAPES[s]);
    assert.ok(SHAPES[split].some((x) => prompt.includes(x)));
    assert.ok(!others.some((x) => prompt.includes(x)));
  }
  assert.ok(!queriesPrompt([q('x-1')], 'style').includes('shape:'));
});
