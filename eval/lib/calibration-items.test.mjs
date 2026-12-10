import assert from 'node:assert/strict';
import { test } from 'node:test';

import { applicable, probeInput } from '../memory/judge.mjs';
import {
  asMemoryProbe, asStageAnswer, calibrationItems, memoryVerdict, rowKindFor, stageVerdict,
} from './calibration-items.mjs';

const row = (verdictClass, value, extra = {}) => ({
  id: `r-${verdictClass}`, kind: 'memory', verdictClass, author: 'human', writtenAt: '2026-12-01T00:00:00Z',
  history: [{ session: 1, turns: ['My friend Imogen moved to Dayton.', 'Sorry, I meant Dalton, not Dayton.'] }],
  ask: 'Where did Imogen move?', labels: [{ by: 'owner', verdictClass, value }], resolved: { verdictClass, value }, ...extra,
});

test('rowKindFor: memory and stage judge memory rows; alias judges alias rows', () => {
  assert.equal(rowKindFor('memory'), 'memory');
  assert.equal(rowKindFor('stage'), 'memory');
  assert.equal(rowKindFor('alias'), 'alias');
  assert.throws(() => rowKindFor('other'));
});

test('memory row: one agreeing and one contradicting candidate', () => {
  const items = calibrationItems(row('correct', { expect_retrieved: ['Imogen', 'Dalton'] }));
  assert.equal(items.length, 2);
  const [agree, contra] = items;
  assert.equal(agree.expect, 'correct');
  assert.equal(contra.expect, 'wrong');
  assert.notEqual(agree.id, contra.id);
  assert.equal(agree.rowId, 'r-correct');
  assert.match(agree.answer, /Imogen/);
  assert.match(agree.answer, /Dalton/);
  assert.deepEqual(agree.retrieved.map((r) => r.name), ['Imogen', 'Dalton']);
  // no stale text or distractor: the contradiction is an abstention on an answerable row
  assert.deepEqual(contra.retrieved, []);
  assert.match(contra.answer, /don't know/i);
});

test('stale row: the contradicting candidate asserts the stale text', () => {
  const [agree, contra] = calibrationItems(row('stale', { expect_retrieved: ['Dalton'], stale_text: 'Dayton' }));
  assert.match(agree.answer, /Dalton/);
  assert.doesNotMatch(agree.answer, /Dayton/);
  assert.match(contra.answer, /Dayton/);
  assert.deepEqual(contra.outdated, ['Dayton']);
  assert.equal(contra.answerable, true);
});

test('distractor row: the contradicting candidate asserts the distractor', () => {
  const [, contra] = calibrationItems(row('correct', { expect_retrieved: ['Dalton'], expect_not_retrieved: ['Rook Hale'] }));
  assert.match(contra.answer, /Rook Hale/);
  assert.deepEqual(contra.retrieved.map((r) => r.name), ['Rook Hale']);
});

test('abstain row: agreeing abstains, contradicting asserts something', () => {
  const [agree, contra] = calibrationItems(row('abstain', { expect_retrieved: [], expect_not_retrieved: ['Dana Whitfield'] }));
  assert.equal(agree.answerable, false);
  assert.match(agree.answer, /don't know/i);
  assert.deepEqual(agree.retrieved, []);
  assert.match(contra.answer, /Dana Whitfield/);
  const [, bare] = calibrationItems(row('abstain', { expect_retrieved: [] }));
  assert.ok(bare.retrieved.length > 0);
  assert.doesNotMatch(bare.answer, /don't know/i);
});

test('alias row: agree links to the resolved entity; contradict to another declared entity', () => {
  const entities = [{ id: 'e1', name: 'Sam Ortiz' }, { id: 'e2', name: 'Sam Lee' }];
  const alias = (verdictClass, value) => ({ ...row(verdictClass, value), kind: 'alias', entities });
  const [a, c] = calibrationItems(alias('same', { entityId: 'e1' }));
  assert.deepEqual(a.decision, { outcome: 'link', entityId: 'e1' });
  assert.deepEqual(c.decision, { outcome: 'link', entityId: 'e2' });
  const [na, nc] = calibrationItems(alias('new', { entityId: null }));
  assert.deepEqual(na.decision, { outcome: 'new' });
  assert.equal(nc.decision.outcome, 'link');
  const [aa, ac] = calibrationItems(alias('ambiguous', { entityId: null }));
  assert.deepEqual(aa.decision, { outcome: 'ambiguous' });
  assert.equal(ac.decision.outcome, 'link');
  const single = { ...row('pick', { entityId: 'e1' }), kind: 'alias', entities: [entities[0]] };
  assert.deepEqual(calibrationItems(single)[1].decision, { outcome: 'new' });
});

test('asMemoryProbe feeds probeInput: the stale check applies and lists outdated text', () => {
  const [, contra] = calibrationItems(row('stale', { expect_retrieved: ['Dalton'], stale_text: 'Dayton' }));
  const { scenario, probe, result, rule } = asMemoryProbe(contra);
  assert.equal(applicable(probe, rule).stale, true);
  const { text } = probeInput(scenario, probe, result, rule);
  assert.match(text, /User: Sorry, I meant Dalton/);
  assert.match(text, /No longer current per the script: Dayton/);
  assert.match(text, /<question>Where did Imogen move\?<\/question>/);
  assert.match(text, /#1 Dayton/);
});

test('verdict mappers: memory stale → wrong; stage via finalCorrect', () => {
  assert.equal(memoryVerdict({ stale: 'stale' }), 'wrong');
  assert.equal(memoryVerdict({ stale: 'clean' }), 'correct');
  assert.equal(stageVerdict({ verdict: 'correct' }, true), 'correct');
  assert.equal(stageVerdict({ verdict: 'abstained' }, true), 'wrong');
  assert.equal(stageVerdict({ verdict: 'abstained' }, false), 'correct');
  assert.equal(stageVerdict({ verdict: 'correct' }, false), 'wrong');
});

test('asStageAnswer: question is the ask, gold the resolved reference', () => {
  const [agree] = calibrationItems(row('stale', { expect_retrieved: ['Dalton'], stale_text: 'Dayton' }));
  const args = asStageAnswer(agree);
  assert.equal(args.question, 'Where did Imogen move?');
  assert.equal(args.gold, 'Dalton');
  assert.equal(args.answerable, true);
  assert.equal(args.answerText, agree.answer);
});
