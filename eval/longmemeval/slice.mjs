// LongMemEval (MIT, xiaowu0162/longmemeval-cleaned, oracle file) as an outside check for Lumen's memory.
// A small slice: knowledge-update and abstention questions with the shortest histories. Each chat session
// becomes one Lumen session of the user's own lines (Lumen is a journal; assistant replies aren't memory).
// Scored by code: did the gold answer reach Lumen's context, and did the answer contain it (or abstain).
// Long gold answers can't be matched reliably by code; they're flagged for review, never guessed.

const turns = (x) => x.haystack_sessions.reduce((n, s) => n + s.filter((t) => t.role === 'user').length, 0);
const byLength = (a, b) => turns(a) - turns(b) || a.question_id.localeCompare(b.question_id);
export const isAbstain = (x) => x.question_id.endsWith('_abs');

export function selectSlice(data, { update = 20, abstain = 10 } = {}) {
  const ku = data.filter((x) => x.question_type === 'knowledge-update' && !isAbstain(x)).sort(byLength).slice(0, update);
  const ab = data.filter(isAbstain).sort(byLength).slice(0, abstain);
  return [...ku, ...ab];
}

/** A memory-eval style scenario: sessions of user lines (with their dates) and one probe. */
export function toScenario(x) {
  return {
    id: `lme-${x.question_id}`,
    category: 'longmemeval',
    sessions: x.haystack_sessions.map((s, i) => ({ date: x.haystack_dates[i], turns: s.filter((t) => t.role === 'user').map((t) => t.content) })),
    probes: [{ ask: x.question, lme: { questionId: x.question_id, type: x.question_type, answer: String(x.answer), abstain: isAbstain(x), date: x.question_date } }],
  };
}

const NUMBER_WORDS = { once: '1', twice: '2', thrice: '3', zero: '0', one: '1', two: '2', three: '3', four: '4', five: '5', six: '6', seven: '7', eight: '8', nine: '9', ten: '10', eleven: '11', twelve: '12', thirteen: '13', fourteen: '14', fifteen: '15', sixteen: '16', seventeen: '17', eighteen: '18', nineteen: '19', twenty: '20' };
const FILLER = new Set(['about', 'around', 'roughly', 'approximately', 'the', 'a', 'an', 'times']);
export function normalize(text) {
  return String(text).toLowerCase().replace(/(\d),(\d{3})/g, '$1$2').replace(/[^a-z0-9: ]+/g, ' ')
    .split(/\s+/).filter(Boolean).map((w) => NUMBER_WORDS[w] ?? w).join(' ');
}

/** What code looks for in the answer: the gold answer without filler words; long answers → review. */
export function goldKey(answer) {
  const words = normalize(answer).split(' ').filter((w) => !FILLER.has(w));
  return words.length > 3 ? { key: words.join(' '), review: true } : { key: words.join(' '), review: false };
}

const ABSTAIN = /\b(don'?t (know|have|recall|remember)|do not (know|have)|(didn'?t|did not|haven'?t|have not|never) (mention|say|tell|told|share)|no (record|mention|information)|not sure|can'?t (find|recall|remember)|couldn'?t find|you haven'?t told|don'?t think you'?(ve| have)? (told|mentioned|said))\b/i;

/** Code verdicts for one question. */
export function scoreItem(item, { context, answer }) {
  if (item.abstain) {
    return { questionId: item.question_id, abstain: true, inContext: null, answerCorrect: ABSTAIN.test(answer), review: false };
  }
  const { key, review } = goldKey(item.answer);
  const has = (text) => ` ${normalize(text)} `.includes(` ${key} `);
  return { questionId: item.question_id, abstain: false, inContext: review ? null : has(context), answerCorrect: review ? null : has(answer), review };
}
