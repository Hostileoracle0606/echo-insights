import assert from 'node:assert/strict';
import test from 'node:test';

import { QUERIES_SYSTEM, queriesPrompt } from './prompts.mjs';

const q = (id) => ({ id, intent: 'Ask how the thing the user is working on with their sister is going, without naming the project or the person.', avoidTerms: [] });

test('the query writer is told not to reuse stock question wording', () => {
  assert.match(QUERIES_SYSTEM, /stock/i);
  assert.match(QUERIES_SYSTEM, /working on with my/);
});

test('each question gets a deterministic, varied sentence-shape hint', () => {
  const a = queriesPrompt([q('train-0001-q1')], 'style');
  assert.equal(a, queriesPrompt([q('train-0001-q1')], 'style'));
  const shapes = new Set(Array.from({ length: 40 }, (_, i) => queriesPrompt([q(`train-${i}-q1`)], 'style').match(/shape: ([^\n]*)/)?.[1]));
  assert.ok(shapes.size >= 6, `only ${shapes.size} distinct shapes`);
  assert.ok(!shapes.has(undefined));
});
