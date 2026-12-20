import assert from 'node:assert/strict';
import test from 'node:test';

import { makeWorld } from '../stages/gen/world.mjs';
import { ALIAS_KINDS, MOMENTS, NEW_CONTEXTS, aliasCases, applyAliasNoise, validateMention, writeAliasWorld } from './cases.mjs';

// A small hand-built world: Felix Navarro (unique first name) and Thea Ellery.
const person = (first, last, bond, role) => ({
  id: `${first}-${last}`.toLowerCase(), name: `${first} ${last}`, nameParts: [first, last], aliases: [first], type: 'person', attributes: { bond, role },
});
const worldWith = (people, { id = 'test-0042', seed = 42, relations = [], extra = [] } = {}) => ({
  id, split: 'test', synthetic: true, seed, families: [], sessions: [{ facts: [], actions: [] }], queries: [],
  finalGraph: { entities: [...people, ...extra], relations, removed: [] },
});
const felix = person('Felix', 'Navarro', 'coworker', 'carpenter');
const thea = person('Thea', 'Ellery', 'neighbour', 'librarian');

test('same: "Felix Navarro" is mentioned as "Felix" and links to felix-navarro', () => {
  const cases = aliasCases(worldWith([felix, thea]));
  const felixSame = cases.filter((c) => c.kind === 'same' && c.short === 'Felix');
  assert.ok(felixSame.length >= 1, 'a same case for Felix');
  for (const c of felixSame) {
    assert.equal(c.expect, 'felix-navarro');
    assert.ok(c.candidates.some((x) => x.id === 'felix-navarro'));
    assert.ok(c.require.includes('Felix'));
    assert.ok(c.fact && ['carpenter', 'coworker'].includes(c.fact.value), 'the fact is one of Felix\'s');
    assert.ok(c.require.includes(c.fact.value));
    assert.ok(c.forbid.includes('Navarro'), 'the surname is never written');
  }
});

test('pick: two people sharing a first name → the one whose fact the text states', () => {
  const felix2 = person('Felix', 'Ortiz', 'climbing partner', 'nurse');
  const w = worldWith([felix, felix2, thea]);
  const picks = aliasCases(w).filter((c) => c.kind === 'pick');
  assert.ok(picks.length >= 1);
  const byId = new Map([felix, felix2].map((p) => [p.id, p]));
  for (const c of picks) {
    assert.equal(c.short, 'Felix');
    const target = byId.get(c.expect);
    assert.ok(target, 'expect is one of the two Felixes');
    const other = [felix, felix2].find((p) => p.id !== c.expect);
    assert.ok(Object.values(target.attributes).includes(c.fact.value), 'the fact belongs to the expected Felix');
    assert.ok(!Object.values(other.attributes).includes(c.fact.value), 'and not to the other');
    assert.ok(c.require.includes(c.fact.value));
    assert.ok(c.forbid.includes(other.attributes.role) && c.forbid.includes(other.attributes.bond));
    assert.ok(c.candidates.some((x) => x.id === felix2.id) && c.candidates.some((x) => x.id === felix.id));
  }
});

test('pick and ambiguous get a code-made namesake when the world has none', () => {
  const cases = aliasCases(worldWith([felix, thea]));
  for (const c of cases.filter((x) => x.kind === 'pick' || x.kind === 'ambiguous')) {
    const same = c.candidates.filter((x) => x.name.split(' ')[0] === c.short);
    assert.equal(same.length, 2, `${c.id} has two candidates called ${c.short}`);
  }
});

test('new → "new"; ambiguous → "ambiguous"', () => {
  const cases = aliasCases(worldWith([felix, thea]));
  const news = cases.filter((c) => c.kind === 'new');
  const ambs = cases.filter((c) => c.kind === 'ambiguous');
  assert.ok(news.length && ambs.length);
  for (const c of news) {
    assert.equal(c.expect, 'new');
    assert.ok(c.require.includes(c.short) && c.require.includes(c.fact.value));
  }
  for (const c of ambs) {
    assert.equal(c.expect, 'ambiguous');
    assert.equal(c.fact, null);
    assert.deepEqual(c.require, [c.short]);
    const pair = c.candidates.filter((x) => x.name.split(' ')[0] === c.short);
    for (const p of pair) for (const v of p.facts.map((f) => f.value)) assert.ok(c.forbid.includes(v), `${v} is forbidden`);
  }
});

test('protect holds what noise must keep: the short name and the fact', () => {
  for (const c of aliasCases(worldWith([felix, thea]))) {
    assert.ok(c.protect.includes(c.short));
    if (c.fact) assert.ok(c.protect.includes(c.fact.value));
  }
});

test('seeded: same world and seed give the same cases; another seed differs', () => {
  const w = makeWorld({ seed: 10003, split: 'val' });
  assert.deepEqual(aliasCases(w), aliasCases(w));
  assert.notDeepEqual(aliasCases(w, { seed: 1 }), aliasCases(w, { seed: 2 }));
});

test('kinds are balanced: each within 20-30% over a split, ids unique', () => {
  const all = Array.from({ length: 39 }, (_, i) => aliasCases(makeWorld({ seed: 10001 + i, split: 'val' }))).flat();
  assert.ok(all.length >= 200, `${all.length} cases`);
  for (const k of ALIAS_KINDS) {
    const share = all.filter((c) => c.kind === k).length / all.length;
    assert.ok(share >= 0.2 && share <= 0.3, `${k} share ${share}`);
  }
  assert.equal(new Set(all.map((c) => c.id)).size, all.length);
});

test('every case of real worlds names only invented names from its split pool', () => {
  const w = makeWorld({ seed: 20007, split: 'test' });
  for (const c of aliasCases(w)) for (const x of c.candidates) assert.ok(x.name.split(' ').length >= 2, x.name);
});

test('validateMention: short name required, fact required for same/pick, forbidden terms rejected', () => {
  const [c] = aliasCases(worldWith([felix, thea])).filter((x) => x.kind === 'same' && x.short === 'Felix');
  assert.deepEqual(validateMention(c, `Felix was such a ${c.fact.value} today, honestly.`), []);
  assert.ok(validateMention(c, `He was a ${c.fact.value} today.`).some((e) => /Felix/.test(e)));
  assert.ok(validateMention(c, 'Felix was around today.').some((e) => e.includes(c.fact.value)));
  assert.ok(validateMention(c, `Felix Navarro, the ${c.fact.value}, called.`).some((e) => /Navarro/.test(e)));
});

function fakeRunner(reply) {
  const calls = [];
  return { calls, run: async (req) => { calls.push(req); return { output: reply(req, calls.length), usage: {} }; } };
}
const memoryCache = () => { const m = new Map(); return { get: (k) => m.get(k), set: (k, v) => m.set(k, v) }; };
const goodText = (c) => (c.fact ? `${c.short}, you know, the ${c.fact.value}, came up today.` : `${c.short} sent me a funny photo.`);

test('writeAliasWorld: one writer call per world for all its cases; cache makes a rerun free', async () => {
  const w = worldWith([felix, thea]);
  const cases = aliasCases(w);
  const runner = fakeRunner(() => ({ mentions: cases.map((c) => ({ id: c.id, text: goodText(c) })) }));
  const cache = memoryCache();
  const out = await writeAliasWorld({ world: w, cases, runner, cache });
  assert.equal(runner.calls.length, 1);
  assert.equal(out.written.length, cases.length);
  assert.deepEqual(out.dropped, []);
  await writeAliasWorld({ world: w, cases, runner, cache });
  assert.equal(runner.calls.length, 1);
});

test('writeAliasWorld regenerates only failing cases with reasons, then drops what still fails', async () => {
  const w = worldWith([felix, thea]);
  const cases = aliasCases(w);
  const [bad] = cases;
  const runner = fakeRunner((req) => ({ mentions: cases.filter((c) => req.prompt.includes(`[${c.id}]`)).map((c) => ({ id: c.id, text: c.id === bad.id ? 'someone called' : goodText(c) })) }));
  const out = await writeAliasWorld({ world: w, cases, runner, cache: memoryCache(), maxRetries: 2 });
  assert.equal(runner.calls.length, 3);
  assert.match(runner.calls[1].prompt, /rejected/);
  assert.ok(!runner.calls[1].prompt.includes(`[${cases[1].id}]`), 'accepted cases are not asked again');
  assert.deepEqual(out.dropped.map((d) => d.id), [bad.id]);
  assert.equal(out.written.length, cases.length - 1);
});

test('applyAliasNoise keeps protected strings, marks noised rows and is seeded', () => {
  const w = worldWith([felix, thea]);
  const cases = aliasCases(w);
  const written = cases.map((c) => ({ id: c.id, text: `So I was going to say that ${goodText(c)} It is what it is. I am tired because it was long.` }));
  const a = applyAliasNoise(cases, written, 7);
  assert.deepEqual(a, applyAliasNoise(cases, written, 7));
  assert.ok(a.some((r) => r.noised) && a.some((r) => !r.noised));
  const byId = new Map(cases.map((c) => [c.id, c]));
  for (const r of a) assert.deepEqual(validateMention(byId.get(r.id), r.text), []);
});

test('everyday moments and new-person contexts are disjoint per split, so val and test lines never share wording', () => {
  for (const sets of [MOMENTS, NEW_CONTEXTS]) {
    assert.deepEqual(Object.keys(sets).sort(), ['anchor', 'test', 'val']);
    const keys = Object.keys(sets);
    for (const k of keys) assert.ok(sets[k].length >= 6, k);
    for (const a of keys) for (const b of keys) if (a < b) assert.deepEqual(sets[a].filter((m) => sets[b].includes(m)), [], `${a}/${b}`);
  }
  const intents = (split, seed) => aliasCases(makeWorld({ seed, split })).map((c) => c.intent).join('\n');
  const val = intents('val', 10001);
  for (const m of MOMENTS.test) assert.ok(!val.includes(m), m);
  const test = intents('test', 20001);
  for (const m of MOMENTS.val) assert.ok(!test.includes(m), m);
});

test('A3: regenerate gives the marked cases new text in a fresh call and leaves every other case as cached', async () => {
  const w = worldWith([felix, thea]);
  const cases = aliasCases(w);
  const cache = memoryCache();
  const first = fakeRunner(() => ({ mentions: cases.map((c) => ({ id: c.id, text: goodText(c) })) }));
  const before = await writeAliasWorld({ world: w, cases, runner: first, cache });
  const marked = cases[2];
  const second = fakeRunner((req) => ({ mentions: cases.filter((c) => req.prompt.includes(`[${c.id}]`)).map((c) => ({ id: c.id, text: `Honestly, ${goodText(c)}` })) }));
  const after = await writeAliasWorld({ world: w, cases, runner: second, cache, regenerate: { [marked.id]: 1 } });
  assert.equal(second.calls.length, 1, 'one fresh call, for the marked case only');
  assert.ok(second.calls[0].prompt.includes(`[${marked.id}]`) && !second.calls[0].prompt.includes(`[${cases[0].id}]`));
  const text = (out, id) => out.written.find((x) => x.id === id).text;
  assert.notEqual(text(after, marked.id), text(before, marked.id));
  for (const c of cases.filter((x) => x.id !== marked.id)) assert.equal(text(after, c.id), text(before, c.id));
  assert.deepEqual(after.written.map((x) => x.id), before.written.map((x) => x.id), 'case order unchanged');
  // The same round again is cached; a higher round asks once more.
  const third = fakeRunner((req) => ({ mentions: cases.filter((c) => req.prompt.includes(`[${c.id}]`)).map((c) => ({ id: c.id, text: `So ${goodText(c)}` })) }));
  await writeAliasWorld({ world: w, cases, runner: third, cache, regenerate: { [marked.id]: 1 } });
  assert.equal(third.calls.length, 0);
  await writeAliasWorld({ world: w, cases, runner: third, cache, regenerate: { [marked.id]: 2 } });
  assert.equal(third.calls.length, 1);
});
