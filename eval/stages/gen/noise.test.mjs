import assert from 'node:assert/strict';
import test from 'node:test';

import { applyNoise, speechNoise } from './noise.mjs';
import { makeWorld } from './world.mjs';
import { writeWorld, writerFor, writerShares } from './write.mjs';

const ids = Array.from({ length: 1000 }, (_, i) => `test-w${i + 1}`);

test('writerFor gives 15-25% openai over 1000 ids and is seeded', () => {
  const picks = ids.map((id, i) => writerFor(id, i + 1));
  const share = picks.filter((p) => p === 'openai').length / picks.length;
  assert.ok(share >= 0.15 && share <= 0.25, `openai share ${share}`);
  assert.ok(picks.every((p) => p === 'openai' || p === 'anthropic'));
  assert.deepEqual(ids.map((id, i) => writerFor(id, i + 1)), picks);
  assert.notDeepEqual(ids.map((id) => writerFor(id, 99)), ids.map((id) => writerFor(id, 100)));
});

const sample = (i) => `Yesterday I met Winifred Tolliver at the clinic in Oslo, and she said the rent is 1450 now. Then we talked about plan number ${i}.`;

test('speechNoise keeps protected strings over 200 seeded runs', () => {
  const protect = ['Winifred Tolliver', 'Oslo', '1450'];
  let changed = 0;
  for (let seed = 1; seed <= 200; seed += 1) {
    const out = speechNoise(sample(seed), { seed, protect });
    for (const p of protect) assert.ok(out.includes(p), `seed ${seed} lost "${p}": ${out}`);
    if (out !== sample(seed)) changed += 1;
  }
  assert.ok(changed > 0);
});

test('speechNoise is deterministic per seed and differs across seeds', () => {
  const opts = (seed) => ({ seed, protect: ['Oslo'] });
  const a = Array.from({ length: 50 }, (_, i) => speechNoise(sample(i), opts(7)));
  const b = Array.from({ length: 50 }, (_, i) => speechNoise(sample(i), opts(7)));
  const c = Array.from({ length: 50 }, (_, i) => speechNoise(sample(i), opts(8)));
  assert.deepEqual(a, b);
  assert.notDeepEqual(a, c);
});

test('speechNoise changes 25-35% of 1000 turns', () => {
  const turns = Array.from({ length: 1000 }, (_, i) => sample(i));
  const changed = turns.filter((t) => speechNoise(t, { seed: 5, protect: ['Winifred Tolliver'] }) !== t).length / 1000;
  assert.ok(changed >= 0.25 && changed <= 0.35, `changed ${changed}`);
});

test('applyNoise marks noised turns, keeps the checks passing and leaves un-noised turns untouched', () => {
  const world = makeWorld({ seed: 3, split: 'test', families: ['temporal_change', 'distractor'] });
  const turns = world.sessions.map((s, i) => ({ session: i + 1, text: s.facts.map((f) => f.statement).join(' '), factIds: s.facts.map((f) => f.id) })).filter((t) => t.factIds.length);
  let noisedAny = false;
  for (let seed = 1; seed <= 40; seed += 1) {
    const out = applyNoise(world, turns, seed);
    assert.equal(out.length, turns.length);
    out.forEach((t, i) => {
      if (t.noised) { noisedAny = true; assert.equal(t.noised, true); assert.notEqual(t.text, turns[i].text); } else assert.equal(t.text, turns[i].text);
    });
  }
  assert.ok(noisedAny);
  assert.equal(turns.some((t) => 'noised' in t), false, 'input is not mutated');
});

test('applyNoise fails loudly when noised text loses a required name', () => {
  const world = makeWorld({ seed: 3, split: 'test', families: ['temporal_change', 'distractor'] });
  const turns = world.sessions.map((s, i) => ({ session: i + 1, text: s.facts.map((f) => f.statement).join(' '), factIds: s.facts.map((f) => f.id) })).filter((t) => t.factIds.length);
  assert.throws(() => applyNoise(world, turns, 1, { noiseImpl: (text) => text.replaceAll(/[A-Z][a-z]+/g, 'x') }), /noise broke/);
});

test('writerShares computes shares from the actual assignment', () => {
  const recs = [{ writer: { family: 'anthropic', model: 'opus' } }, { writer: { family: 'anthropic', model: 'opus' } }, { writer: { family: 'openai', model: 'gpt-6-luna' } }, {}];
  const w = writerShares(recs);
  assert.deepEqual(w, [{ family: 'anthropic', model: 'opus', share: 0.75 }, { family: 'openai', model: 'gpt-6-luna', share: 0.25 }]);
  assert.deepEqual(writerShares([]), [{ family: 'anthropic', model: 'opus', share: 1 }]);
});

test('a Codex-written world uses the same checks and a separate cache key', async () => {
  const world = makeWorld({ seed: 3, split: 'test', families: ['temporal_change', 'distractor'] });
  const reply = (req) => (req.schema.properties.turns
    ? { turns: world.sessions[Number(req.prompt.match(/<session>(\d+)<\/session>/)[1]) - 1].facts.length ? [{ text: world.sessions[Number(req.prompt.match(/<session>(\d+)<\/session>/)[1]) - 1].facts.map((f) => f.statement).join(' '), factIds: world.sessions[Number(req.prompt.match(/<session>(\d+)<\/session>/)[1]) - 1].facts.map((f) => f.id) }] : [] }
    : { queries: world.queries.map((q) => ({ id: q.id, text: `${q.intent.replace(/^Ask /, '').replace(/\.$/, '')}?` })) });
  const m = new Map();
  const cache = { get: (k) => m.get(k), set: (k, v) => m.set(k, v) };
  let n = 0;
  const runner = { run: async (req) => { n += 1; return { output: reply(req), usage: {} }; } };
  await writeWorld({ world, runner, cache, family: 'openai' });
  const first = n;
  await writeWorld({ world, runner, cache, family: 'anthropic' });
  assert.ok(n > first, 'anthropic run does not reuse the openai cache entries');
});
