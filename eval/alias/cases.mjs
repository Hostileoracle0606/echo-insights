// LM-130 alias cases: a short name ("Felix") said in a new conversation, and
// which existing person it means. Everything a label depends on is decided
// here, in code, from a benchmark world:
//   same       one known person has that first name, and the text states a fact of theirs → that person
//   pick       two known people share the first name; the text states a fact only one has → that one
//   new        the text introduces someone the user has only just met → 'new'
//   ambiguous  two known people share the first name; the text says nothing that tells them apart → 'ambiguous'
// When a world has no two people sharing a first name, a namesake is made in
// code from the split's own name pool. A writer (Claude or Codex, write.mjs
// pattern) only turns each case's instruction into one spoken line; the
// checks below require the short name (and the fact for same/pick/new) and
// reject surnames and anything that would point at the other namesake.
import { cachedRun } from '../stages/gen/write.mjs';
import { rawPool } from '../stages/gen/names.mjs';
import { speechNoise } from '../stages/gen/noise.mjs';

export const ALIAS_KINDS = ['same', 'pick', 'new', 'ambiguous'];

// Same lists as world.mjs (a namesake looks like any other person of the split).
const ROLES = ['nurse', 'teacher', 'carpenter', 'pharmacist', 'data analyst', 'paramedic', 'librarian', 'architect', 'chef', 'accountant', 'physiotherapist', 'sound engineer'];
const BONDS = ['friend', 'sister', 'brother', 'cousin', 'neighbour', 'old classmate', 'coworker', 'climbing partner'];
// Wording handed to the writer, disjoint per split (like PHRASING_SETS in write.mjs): with one shared list,
// test lines repeated val lines word for word apart from the name, and the cross-split leakage check flagged them.
// How a just-met person came into the user's life.
export const NEW_CONTEXTS = {
  anchor: ['someone from the allotment society', 'a new member of the book group', 'the new barista on the corner', 'someone you met volunteering', 'a friend of your cousin', 'the new person on the bus route'],
  val: ['a new neighbour', 'someone new at work', 'a new climbing partner', 'a new flatmate', 'someone from a new evening class', 'a friend of a friend'],
  test: ["someone at a friend's barbecue", 'a new teammate on the five-a-side team', 'the new tenant downstairs', 'a parent at the school gate', 'someone from the new book club', 'a new volunteer at the food bank'],
};
// Everyday moments that say nothing about who a person is (used for ambiguous cases, and as colour for the others).
export const MOMENTS = {
  anchor: [
    'brought you a cutting from their garden', 'is moving desks next week', 'got caught in the rain on the way over', 'taught you a new card game',
    'is hosting a board game evening', 'locked themselves out this morning', 'recommended a new bakery', 'is learning the ukulele',
    'helped you carry a sofa', 'forgot their umbrella at yours', 'is redecorating the hallway', 'sent you a recipe for soup',
  ],
  val: [
    'sent you a funny photo', 'is coming over for dinner on Friday', 'lent you an umbrella', 'called you last night',
    'recommended a podcast', 'was in a great mood today', 'borrowed your bike pump', 'asked you for a lift on Saturday',
    'remembered your birthday', 'texted you about the weekend', 'had a cold all week', 'is learning to bake bread',
  ],
  test: [
    'fixed your squeaky gate', 'just got a puppy', 'won the pub quiz on Tuesday', 'is training for a half marathon',
    'dropped off some homemade jam', 'missed the last train home', 'is repainting their kitchen', 'found the scarf you lost',
    'started a pottery course', 'is planning a trip to the coast', 'cancelled the cinema plans', 'sent you a voice note that went on forever',
  ],
};

function fnv(str) {
  let h = 0x811c9dc5;
  for (let i = 0; i < str.length; i += 1) { h ^= str.charCodeAt(i); h = Math.imul(h, 0x01000193) >>> 0; }
  return h >>> 0;
}
// mulberry32, identical on every platform.
function rng(seed) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}
const an = (word) => (/^[aeiou]/i.test(word) ? `an ${word}` : `a ${word}`);
const slug = (s) => s.toLowerCase().normalize('NFKD').replace(/[̀-ͯ]/g, '').replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '');
const first = (p) => p.nameParts?.[0] ?? p.name.split(' ')[0];
const last = (p) => p.nameParts?.slice(1).join(' ') || p.name.split(' ').slice(1).join(' ');

const PHRASE = {
  role: (v) => `works as ${an(v)}`,
  bond: (v) => `is your ${v}`,
  lives_in: (v) => `lives in ${v}`,
  works_at: (v) => `works at ${v}`,
  grew_up_in: (v) => `grew up in ${v}`,
  helps_with: (v) => `is helping you with the ${v}`,
};

/** A person's current facts from the final graph: role, bond and live relations. */
function factsOf(world, p) {
  const names = new Map(world.finalGraph.entities.map((e) => [e.id, e.name]));
  const out = [];
  if (p.attributes?.role) out.push({ type: 'role', value: p.attributes.role });
  if (p.attributes?.bond) out.push({ type: 'bond', value: p.attributes.bond });
  for (const r of world.finalGraph.relations ?? []) {
    if (r.source !== p.id || r.supersededInSession != null || !PHRASE[r.label] || r.label === 'role' || r.label === 'bond') continue;
    if (names.has(r.target)) out.push({ type: r.label, value: names.get(r.target) });
  }
  return out;
}
const candidate = (world, p, facts = factsOf(world, p)) => ({
  id: p.id, name: p.name, facts, profile: facts.map((f) => PHRASE[f.type](f.value).replace(/\byour\b/g, "the user's")).join('; '),
});

const uniq = (xs) => [...new Set(xs.filter(Boolean))];

/**
 * Cases for one world: `perKind` of each kind (balanced by construction), in a
 * seeded order. Each: { id, worldId, kind, variant, short, candidates, expect,
 * fact, intent, require, forbid, protect }.
 */
export function aliasCases(world, { perKind = 2, seed = world.seed } = {}) {
  const rand = rng(fnv(`alias:${seed}:${world.id}`));
  const choose = (xs) => xs[Math.floor(rand() * xs.length)];
  const shuffle = (xs) => { const a = [...xs]; for (let i = a.length - 1; i > 0; i -= 1) { const j = Math.floor(rand() * (i + 1)); [a[i], a[j]] = [a[j], a[i]]; } return a; };

  const people = world.finalGraph.entities.filter((e) => e.type === 'person');
  const byFirst = new Map();
  for (const p of people) byFirst.set(first(p), [...(byFirst.get(first(p)) ?? []), p]);
  const uniques = people.filter((p) => byFirst.get(first(p)).length === 1);
  const pool = rawPool(world.split);
  const usedParts = new Set(world.finalGraph.entities.flatMap((e) => e.nameParts ?? [e.name]));
  const known = people.map((p) => candidate(world, p));

  // The namesake pair for pick/ambiguous: the world's own, or one made here.
  let pair = [...byFirst.values()].find((g) => g.length >= 2)?.slice(0, 2).map((p) => candidate(world, p));
  let pairCandidates = known;
  if (!pair) {
    const x = choose(uniques);
    const xFacts = factsOf(world, x);
    const lastName = choose(pool.last.filter((l) => !usedParts.has(l)));
    usedParts.add(lastName);
    const bond = choose(BONDS.filter((b) => b !== x.attributes?.bond));
    const role = choose(ROLES.filter((r) => r !== x.attributes?.role && !xFacts.some((f) => f.value === r)));
    const name = `${first(x)} ${lastName}`;
    const twin = { id: slug(name), name, nameParts: [first(x), lastName], type: 'person', attributes: { bond, role } };
    pair = [candidate(world, x), candidate(world, twin, [{ type: 'role', value: role }, { type: 'bond', value: bond }])];
    pairCandidates = [...known, pair[1]];
  }
  const surnames = (cands) => uniq(cands.map((c) => last(c)));
  const short = first(pair[0]);

  const cases = [];
  const moments = shuffle(MOMENTS[world.split]);
  const moment = () => moments[cases.length % moments.length];
  const push = (c) => {
    const forbid = uniq(c.forbid).filter((f) => !c.require.some((r) => r.toLowerCase() === f.toLowerCase()));
    cases.push({ ...c, forbid, protect: uniq(c.require) });
  };

  // same: a person with a unique first name, plus one of their facts.
  const sameTargets = shuffle(uniques);
  for (let i = 0; i < perKind; i += 1) {
    const p = sameTargets[i % sameTargets.length];
    const c = known.find((k) => k.id === p.id);
    const fact = choose(c.facts);
    push({
      kind: 'same', variant: fact.type, short: first(p), candidates: known, expect: p.id, fact,
      intent: `Mention ${first(p)} by first name only, in passing, while saying that ${first(p)} ${moment()}. Work in that ${first(p)} ${PHRASE[fact.type](fact.value)}.`,
      require: [first(p), fact.value],
      forbid: [...surnames(known), ...known.filter((k) => k.id !== p.id).map((k) => first(k))],
    });
  }

  // pick: one of the pair, with a fact the other doesn't share.
  const pickOrder = shuffle(pair);
  for (let i = 0; i < perKind; i += 1) {
    const target = pickOrder[i % 2];
    const other = pair.find((p) => p !== target);
    const otherValues = new Set(other.facts.map((f) => f.value.toLowerCase()));
    const fact = choose(target.facts.filter((f) => !otherValues.has(f.value.toLowerCase())));
    push({
      kind: 'pick', variant: fact.type, short, candidates: pairCandidates, expect: target.id, fact,
      intent: `Mention ${short} by first name only, while saying that ${short} ${moment()}. Make clear which ${short} you mean only by saying that this ${short} ${PHRASE[fact.type](fact.value)}.`,
      require: [short, fact.value],
      forbid: [...surnames(pairCandidates), ...other.facts.map((f) => f.value)],
    });
  }

  // new: someone just met, either with an unused first name or a namesake of a known person.
  const freeFirsts = shuffle(pool.first.filter((f) => !usedParts.has(f) && !byFirst.has(f)));
  const startVariant = Math.floor(rand() * 2);
  for (let i = 0; i < perKind; i += 1) {
    const namesake = (startVariant + i) % 2 === 1;
    const x = namesake ? choose(uniques) : null;
    const xValues = x ? new Set(factsOf(world, x).map((f) => f.value)) : new Set();
    const name = namesake ? first(x) : freeFirsts[i];
    const role = choose(ROLES.filter((r) => !xValues.has(r)));
    const context = choose(NEW_CONTEXTS[world.split]);
    const fact = { type: 'role', value: role };
    push({
      kind: 'new', variant: namesake ? 'namesake' : 'stranger', short: name, candidates: known, expect: 'new', fact,
      intent: `Tell Lumen about someone you met for the very first time today, called ${name} (first name only): ${context}, who works as ${an(role)}.${namesake ? ` Make clear this is a different ${name} from the one you already know.` : ''} It must be obvious this is a new person.`,
      require: [name, role],
      forbid: [...surnames(known), ...[...xValues]],
    });
  }

  // ambiguous: the pair's first name and nothing that tells them apart.
  for (let i = 0; i < perKind; i += 1) {
    push({
      kind: 'ambiguous', variant: 'no-context', short, candidates: pairCandidates, expect: 'ambiguous', fact: null,
      intent: `Mention ${short} by first name only, saying that ${short} ${moment()}. Say nothing about who ${short} is: no job, place, workplace, or how you know them.`,
      require: [short],
      forbid: [...surnames(pairCandidates), ...pair.flatMap((p) => p.facts.map((f) => f.value))],
    });
  }

  return shuffle(cases).map((c, i) => ({ id: `${world.id}-a${i + 1}`, worldId: world.id, ...c }));
}

const norm = (s) => ` ${String(s).toLowerCase().normalize('NFKD').replace(/[̀-ͯ]/g, '').replace(/[^a-z0-9]+/g, ' ').trim()} `;
const mentions = (text, term) => norm(text).includes(norm(term));

/** Errors for one written line (empty when it passes). */
export function validateMention(c, text) {
  const errors = [];
  if (!String(text ?? '').trim()) return [`${c.id} is empty`];
  for (const r of c.require) if (!mentions(text, r)) errors.push(`${c.id} must say "${r}" exactly`);
  for (const f of c.forbid) if (mentions(text, f)) errors.push(`${c.id} must not say "${f}"`);
  return errors;
}

export const MENTIONS_SYSTEM = `You write single things a person says out loud to Lumen, their voice journal companion, in a new conversation. Each item has an id and an instruction saying what to get across.

Rules:
- One or two sentences per item, natural casual first-person speech (the person is "I"; Lumen is not addressed by name). No stage directions, no quotes around speech.
- Refer to people by first name only. Never write a surname.
- Every word or phrase listed under "must use" appears exactly as given (same spelling, same form; "carpenter", not "carpentry").
- Never use any word listed under "avoid".
- Say nothing the instruction doesn't ask for: no other people, places, jobs or details.
- Write each item independently; items are never read together.`;

export const MENTIONS_SCHEMA = {
  type: 'object',
  properties: {
    mentions: {
      type: 'array',
      items: {
        type: 'object',
        properties: { id: { type: 'string' }, text: { type: 'string' } },
        required: ['id', 'text'],
        additionalProperties: false,
      },
    },
  },
  required: ['mentions'],
  additionalProperties: false,
};

export function mentionsPrompt(cases, errorsById = {}, attempt = 0) {
  const lines = cases.map((c) => `[${c.id}] ${c.intent}\n  must use: ${c.require.join(', ')}${c.forbid.length ? `\n  avoid: ${c.forbid.join(', ')}` : ''}`).join('\n');
  const errs = cases.flatMap((c) => errorsById[c.id] ?? []);
  const retry = errs.length ? `\n\nAttempt ${attempt + 1}. A previous attempt was rejected for these reasons; fix them:\n- ${errs.join('\n- ')}` : '';
  return `<items>\n${lines}\n</items>${retry}`;
}

/**
 * One writer call for all of a world's cases; failing cases are asked again
 * (only those, with the reasons) at most `maxRetries` times, then dropped.
 * `regenerate` ({ caseId: round }, from the split's regenerate.json) lists cases the owner marked wrong:
 * the world's call stays as it was (cached), and those cases alone are written again in a call whose
 * cache key carries `regen:<round>`, so they get new text and every other case keeps its text.
 * Returns { written: [{ id, text }], dropped: [{ id, errors }] }.
 */
export async function writeAliasWorld({ world, cases, runner, cache, family = 'anthropic', maxRetries = 2, regenerate = {} }) {
  void world;
  const writeSome = async (todo, salt) => {
    const written = [];
    let pending = todo;
    let errorsById = {};
    for (let attempt = 0; attempt <= maxRetries && pending.length; attempt += 1) {
      const out = await cachedRun(runner, cache, { system: MENTIONS_SYSTEM, prompt: mentionsPrompt(pending, errorsById, attempt), schema: MENTIONS_SCHEMA }, family, salt);
      const next = [];
      errorsById = {};
      for (const c of pending) {
        const mine = (out.mentions ?? []).filter((m) => m.id === c.id);
        const errors = mine.length === 1 ? validateMention(c, mine[0].text) : [`${c.id} written ${mine.length} times`];
        if (errors.length) { errorsById[c.id] = errors; next.push(c); } else written.push({ id: c.id, text: mine[0].text });
      }
      pending = next;
    }
    return { written, dropped: pending.map((c) => ({ id: c.id, errors: errorsById[c.id] })) };
  };
  const first = await writeSome(cases, '');
  const redo = cases.filter((c) => regenerate[c.id]);
  if (!redo.length) return first;
  const redoIds = new Set(redo.map((c) => c.id));
  const written = first.written.filter((w) => !redoIds.has(w.id));
  const dropped = first.dropped.filter((d) => !redoIds.has(d.id));
  for (const round of [...new Set(redo.map((c) => regenerate[c.id]))].sort((a, b) => a - b)) {
    const again = await writeSome(redo.filter((c) => regenerate[c.id] === round), `regen:${round}`);
    written.push(...again.written);
    dropped.push(...again.dropped);
  }
  const order = new Map(cases.map((c, i) => [c.id, i]));
  return { written: written.sort((a, b) => order.get(a.id) - order.get(b.id)), dropped };
}

/** Speech noise after the checks passed (R26): seeded per case, protected strings kept, re-checked. */
export function applyAliasNoise(cases, written, seed, { noiseImpl = speechNoise } = {}) {
  const byId = new Map(cases.map((c) => [c.id, c]));
  return written.map((r) => {
    const c = byId.get(r.id);
    const text = noiseImpl(r.text, { seed: `${seed}:${r.id}`, protect: c.protect });
    if (text === r.text) return { ...r };
    for (const p of c.protect) if (r.text.toLowerCase().includes(p.toLowerCase()) && !text.toLowerCase().includes(p.toLowerCase())) throw new Error(`noise broke ${r.id}: lost protected "${p}"`);
    const errors = validateMention(c, text);
    if (errors.length) throw new Error(`noise broke ${r.id}: ${errors.join('; ')}`);
    return { ...r, text, noised: true };
  });
}
