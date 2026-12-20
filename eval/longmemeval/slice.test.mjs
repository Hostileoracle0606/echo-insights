import assert from 'node:assert/strict';
import test from 'node:test';

import { goldKey, scoreItem, selectSlice, toScenario } from './slice.mjs';

const item = (id, type, answer, sessions) => ({
  question_id: id, question_type: type, question: `q ${id}?`, answer, question_date: '2023/06/03 (Sat) 09:01',
  haystack_dates: sessions.map(() => '2023/05/28 (Sun) 06:23'), haystack_session_ids: sessions.map((_, i) => `s${i}`),
  haystack_sessions: sessions.map((n) => Array.from({ length: n }, (_, j) => ({ role: j % 2 ? 'assistant' : 'user', content: `turn ${j}` }))),
  answer_session_ids: ['s0'],
});

test('slice: knowledge-update and abstention questions with the shortest histories, deterministic', () => {
  const data = [
    item('a', 'knowledge-update', '7', [6, 6]), item('b', 'knowledge-update', '9', [2]),
    item('c', 'multi-session', 'x', [2]), item('d_abs', 'single-session-user', 'You did not mention this information.', [4]),
    item('e_abs', 'multi-session', 'You did not mention this information.', [2]),
  ];
  const s = selectSlice(data, { update: 1, abstain: 1 });
  assert.deepEqual(s.map((x) => x.question_id), ['b', 'e_abs']);
  assert.deepEqual(selectSlice(data, { update: 1, abstain: 1 }).map((x) => x.question_id), s.map((x) => x.question_id));
});

test('scenario: one Lumen session per chat session, user lines only, dates kept', () => {
  const sc = toScenario(item('a', 'knowledge-update', '7', [4, 2]));
  assert.equal(sc.sessions.length, 2);
  assert.deepEqual(sc.sessions[0].turns, ['turn 0', 'turn 2']);
  assert.equal(sc.sessions[0].date, '2023/05/28 (Sun) 06:23');
  assert.equal(sc.probes[0].ask, 'q a?');
});

test('gold key: short answers match by code, long ones go to review', () => {
  assert.deepEqual(goldKey('1300'), { key: '1300', review: false });
  assert.deepEqual(goldKey('about two hours'), { key: '2 hours', review: false });
  assert.equal(goldKey('When you just started your new role you led 4 engineers').review, true);
});

test('scoring: number words, abstention markers, and review flags', () => {
  const ku = { question_id: 'a', abstain: false, answer: '2 times' };
  assert.equal(scoreItem(ku, { context: 'met Alex twice', answer: "You've met up twice." }).answerCorrect, true);
  assert.equal(scoreItem(ku, { context: 'met Alex twice', answer: 'Three times.' }).answerCorrect, false);
  assert.equal(scoreItem(ku, { context: 'met Alex twice', answer: 'Three times.' }).inContext, true);
  const ab = { question_id: 'b_abs', abstain: true, answer: 'You did not mention this information.' };
  assert.equal(scoreItem(ab, { context: '', answer: "I don't think you've told me about a hamster." }).answerCorrect, true);
  assert.equal(scoreItem(ab, { context: '', answer: 'Your hamster is called Biscuit.' }).answerCorrect, false);
  assert.equal(scoreItem({ question_id: 'c', abstain: false, answer: 'When you just started your new role you led 4 engineers' }, { context: '', answer: 'x' }).review, true);
});
