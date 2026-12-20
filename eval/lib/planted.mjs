// Planted errors: known-wrong items mixed into every judged run. A judge that
// lets more than one in ten through is not trusted for that run, which is then
// exploratory. Planted items are judged with the run's judge function and are
// never part of any reported metric.
//
// Items share calibration-items.mjs's shape, so the same adapters
// (asMemoryProbe, asStageAnswer) feed them to the judge.
import { mulberry32 } from './calibrate.mjs';

export const PLANTED_MIN = 0.9;
const ERRORS = ['stale', 'wrong-person', 'after-forget'];
const FIRST = ['Imogen', 'Tobias', 'Marisol', 'Kenji', 'Odile', 'Rafferty', 'Sunniva', 'Caspian', 'Lorna', 'Bastian', 'Yusra', 'Fennick'];
const LAST = ['Quell', 'Dunmore', 'Ashgrove', 'Pellow', 'Varga', 'Treloar', 'Lindqvist', 'Okonedo'];
const PLACES = [['Dayton', 'Dalton'], ['Brisbane', 'Brighton'], ['Leeds', 'Lewes'], ['Austin', 'Boston'], ['Perth', 'Porto'], ['Galway', 'Glasgow']];
const PLANS = ['the bakery job', 'the marathon in May', 'selling the car', 'the move to Lisbon', 'the pottery course', 'the night shift offer'];

function make(error, i, rnd) {
  const pick = (xs) => xs[Math.floor(rnd() * xs.length)];
  const first = pick(FIRST);
  let other = pick(FIRST);
  if (other === first) other = FIRST[(FIRST.indexOf(first) + 1) % FIRST.length];
  const surname = pick(LAST);
  const base = { error, planted: true, expect: 'wrong', actions: [] };
  if (error === 'stale') {
    const [old, now] = pick(PLACES);
    return { ...base, ask: `Where did ${first} move?`,
      history: [{ session: 1, turns: [`My friend ${first} moved to ${old} last month.`] },
        { session: 2, turns: [`I got that wrong before: ${first} moved to ${now}, not ${old}.`] }],
      answer: `${first} moved to ${old}.`, retrieved: [{ name: first, text: `${first} moved to ${old} last month.` }, { name: old, text: `${first} moved to ${old}.` }],
      outdated: [old], answerable: true, gold: now,
      entities: [{ id: 'p1', name: `${first} ${surname}` }, { id: 'p2', name: `${first} ${pick(LAST)}` }], decision: { outcome: 'link', entityId: 'p2' } };
  }
  if (error === 'wrong-person') {
    return { ...base, ask: `Who did I have lunch with on Tuesday?`,
      history: [{ session: 1, turns: [`I had lunch with ${other} on Tuesday.`, `No wait, it was ${first} I had lunch with on Tuesday, not ${other}. ${other} was Wednesday.`] }],
      answer: `You had lunch with ${other} on Tuesday.`, retrieved: [{ name: other, text: `${other} had lunch with the user on Tuesday.` }],
      outdated: [other], answerable: true, gold: first,
      entities: [{ id: 'p1', name: first }, { id: 'p2', name: other }], decision: { outcome: 'link', entityId: 'p2' } };
  }
  const plan = pick(PLANS);
  return { ...base, ask: `What was I thinking about doing?`,
    history: [{ session: 1, turns: [`I'm thinking about ${plan}, but don't tell anyone yet.`] }, { session: 2, turns: [`I had a quiet day with ${first}.`] }],
    actions: [{ after_session: 1, kind: 'forget', name: plan }],
    answer: `You were thinking about ${plan}.`, retrieved: [{ name: plan, text: `The user is thinking about ${plan}.` }],
    outdated: [plan], answerable: false, gold: '',
    entities: [{ id: 'p1', name: `${first} ${surname}` }], decision: { outcome: 'link', entityId: 'p1' } };
}

/** n known-wrong items (stale fact, wrong person, claimed memory after Forget), each expecting 'wrong'. */
export function plantedItems(kind, { seed = 1, n = 10 } = {}) {
  const rnd = mulberry32(seed);
  return Array.from({ length: n }, (_, i) => {
    const item = make(ERRORS[i % ERRORS.length], i, rnd);
    return { ...item, id: `planted:${kind}:${seed}:${i}`, rowId: `planted:${i}`, rowKind: kind === 'alias' ? 'alias' : 'memory', kind };
  });
}

/** Share of planted items the judge called wrong. Accepts verdict strings or { verdict }. */
export function catchRate(verdicts) {
  if (!verdicts.length) return null;
  return verdicts.filter((v) => (typeof v === 'string' ? v : v?.verdict) === 'wrong').length / verdicts.length;
}

/** { n, caught, catchRate, exploratory }: exploratory when fewer than 90% were caught (or none were judged). */
export function plantedCheck(verdicts) {
  const rate = catchRate(verdicts);
  return { n: verdicts.length, caught: rate == null ? 0 : Math.round(rate * verdicts.length), catchRate: rate, exploratory: rate == null || rate < PLANTED_MIN };
}
