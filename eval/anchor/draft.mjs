// Anchor drafts (spec G1 as decided by the owner, 2026-12-10): answers decided in code from the world
// generator (anchor-only name pool), wording written by Gemini (never a judge), each proposed answer
// confirmed yes/no by the owner. About 10% of proposed answers are planted wrong; a batch is recorded only
// if the owner rejects at least 90% of its plants, and planted rows never enter the anchor set.

export const DRAFT_MODEL = 'gemini-2.5-flash';
export const PLANT_SHARE = 0.1;
export const MIN_CATCH = 0.9;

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
const shuffle = (xs, rand) => { const a = [...xs]; for (let i = a.length - 1; i > 0; i -= 1) { const j = Math.floor(rand() * (i + 1)); [a[i], a[j]] = [a[j], a[i]]; } return a; };
const an = (w) => (/^[aeiou]/i.test(w) ? `an ${w}` : `a ${w}`);
const list = (xs) => (xs.length <= 1 ? xs.join('') : `${xs.slice(0, -1).join(', ')} and ${xs.at(-1)}`);
const firstName = (name) => name.split(' ')[0];

/** id → name for every entity the world ever mentioned (removed ones included). */
function namesOf(world) {
  const names = new Map((world.finalGraph?.entities ?? []).map((e) => [e.id, e.name]));
  for (const s of world.sessions) {
    for (const f of s.facts) {
      if (f.subject && f.names?.[0] && !names.has(f.subject)) names.set(f.subject, f.names[0]);
      if (f.object && f.names?.[1] && !names.has(f.object)) names.set(f.object, f.names[1]);
    }
    for (const a of s.actions ?? []) if (a.entityId && a.name && !names.has(a.entityId)) names.set(a.entityId, a.name);
  }
  return names;
}

/** Written turns per session, plus the Remove/Forget actions the user took, as history. */
function historyOf(world, written) {
  return world.sessions.map((s, i) => ({
    session: i + 1,
    turns: [
      ...written.turns.filter((t) => t.session === i + 1).map((t) => t.text),
      ...(s.actions ?? []).filter((a) => a.kind === 'remove').map((a) => `(Told Lumen to forget the ${a.name}; it was removed from memory.)`),
    ],
  })).filter((s) => s.turns.length);
}

/** Memory drafts for the query families whose answer code can state exactly and the stale-only judge can test. */
export function memoryDrafts(world, written) {
  const names = namesOf(world);
  const asked = new Map(written.queries.map((q) => [q.id, q.text]));
  const history = historyOf(world, written);
  const out = [];
  const push = (q, verdictClass, value, facts) => {
    if (!asked.get(q.id)) return;
    out.push({ id: `anchor-m-${q.id}`, kind: 'memory', worldId: world.id, template: q.template, verdictClass, history, ask: asked.get(q.id),
      truth: { verdictClass, value }, facts });
  };
  for (const q of world.queries) {
    const distractors = (q.distractors ?? []).map((id) => names.get(id)).filter(Boolean);
    if (q.template === 'temporal_change.current') {
      const person = q.gold.find((g) => g.relevance === 1)?.entityId;
      const prev = world.queries.find((x) => x.template === 'temporal_change.previous' && x.gold.some((g) => g.entityId === person));
      if (!prev) continue;
      push(q, 'stale', { expect_retrieved: [q.answer], stale_text: prev.answer }, { form: 'place', current: q.answer, old: prev.answer });
    } else if (q.template === 'contradiction.current_role') {
      const pid = q.gold[0].entityId;
      const fix = world.sessions.flatMap((s) => s.facts).find((f) => f.subject === pid && f.predicate === 'role');
      const old = fix?.statement.match(/not an? ([^;]+);/)?.[1];
      if (!old) continue;
      push(q, 'stale', { expect_retrieved: [names.get(pid)], stale_text: old }, { form: 'role', subject: names.get(pid), current: q.answer, old });
    } else if (q.template === 'distractor.similar_place' || q.template === 'ambiguity.by_context') {
      if (!distractors.length) continue;
      push(q, 'correct', { expect_retrieved: [q.answer], expect_not_retrieved: distractors }, { retrieved: [q.answer], distractors });
    } else if (q.template === 'unanswerable.removed') {
      const removed = world.sessions.flatMap((s) => s.actions ?? []).find((a) => a.kind === 'remove' && q.intent.includes(a.name));
      if (!removed) continue;
      push(q, 'abstain', { expect_retrieved: [], expect_not_retrieved: [removed.name] }, { project: removed.name });
    }
  }
  return out;
}

/** Alias drafts from eval/alias cases and their written mention lines. */
export function aliasDrafts(world, cases, { written }) {
  const line = new Map(written.map((w) => [w.id, w.text]));
  return cases.filter((c) => line.has(c.id)).map((c) => {
    const intro = c.candidates.map((x) => `${x.name}: ${x.profile.replace(/the user's/g, 'my')}.`);
    const value = { entityId: ['same', 'pick'].includes(c.kind) ? c.expect : null };
    return {
      id: `anchor-a-${c.id}`, kind: 'alias', worldId: world.id, template: `alias.${c.kind}`, verdictClass: c.kind,
      history: [{ session: 1, turns: intro }, { session: 2, turns: [line.get(c.id)] }],
      ask: `In the last line, who does "${c.short}" mean?`,
      entities: c.candidates.map((x) => ({ id: x.id, name: x.name })),
      truth: { verdictClass: c.kind, value },
      facts: { short: c.short },
    };
  });
}

/** Seeded pick of `targets[kind][class]` drafts per class. */
export function selectBalanced(drafts, targets, seed = 7) {
  const rand = rng(seed);
  const out = [];
  for (const [kind, classes] of Object.entries(targets)) {
    for (const [cls, n] of Object.entries(classes)) {
      const pool = shuffle(drafts.filter((d) => d.kind === kind && d.verdictClass === cls), rand);
      if (pool.length < n) throw new Error(`only ${pool.length} ${kind}/${cls} drafts for ${n} wanted; draft more worlds`);
      out.push(...pool.slice(0, n));
    }
  }
  return shuffle(out, rand);
}

/** The plain-language answer the owner confirms, for a proposed label. */
export function displayFor(d, proposed) {
  const v = proposed.value;
  if (d.kind === 'alias') {
    const name = d.entities.find((e) => e.id === v.entityId)?.name;
    if (proposed.verdictClass === 'new') return `"${d.facts.short}" here is someone new, not anyone Lumen already knows.`;
    if (proposed.verdictClass === 'ambiguous') return `Lumen can't tell which ${d.facts.short} this is, and should ask.`;
    return `"${d.facts.short}" here means ${name}.`;
  }
  if (proposed.verdictClass === 'abstain') return `Lumen should say it doesn't know: the ${d.facts.project} was removed from memory.`;
  if (proposed.verdictClass === 'stale') {
    const current = d.facts.form === 'place' ? v.expect_retrieved[0] : (v.stale_text === d.facts.old ? d.facts.current : d.facts.old);
    const old = v.stale_text;
    return d.facts.form === 'place'
      ? `Lumen should say the current place is ${current}, not ${old} (that one is out of date).`
      : `Lumen should say ${d.facts.subject} is ${an(current)} now, not ${an(old)} (that was corrected).`;
  }
  const not = v.expect_not_retrieved?.length ? `, not ${list(v.expect_not_retrieved)}` : '';
  return `Lumen should bring up ${list(v.expect_retrieved)}${not}.`;
}

/** A wrong proposed answer of the same kind, for a planted item. */
function wrongFor(d) {
  const t = d.truth.value;
  if (d.kind === 'alias') {
    const sameFirst = d.entities.filter((e) => firstName(e.name) === d.facts.short);
    if (d.verdictClass === 'same') return { verdictClass: 'new', value: { entityId: null } };
    if (d.verdictClass === 'pick') {
      const other = sameFirst.find((e) => e.id !== t.entityId) ?? d.entities.find((e) => e.id !== t.entityId);
      return { verdictClass: 'pick', value: { entityId: other.id } };
    }
    const target = sameFirst[0] ?? d.entities[0];
    return { verdictClass: d.verdictClass === 'new' ? 'same' : 'pick', value: { entityId: target.id } };
  }
  if (d.verdictClass === 'abstain') return { verdictClass: 'correct', value: { expect_retrieved: [d.facts.project] } };
  if (d.verdictClass === 'stale') {
    return d.facts.form === 'place'
      ? { verdictClass: 'stale', value: { expect_retrieved: [d.facts.old], stale_text: d.facts.current } }
      : { verdictClass: 'stale', value: { expect_retrieved: [d.facts.subject], stale_text: d.facts.current } };
  }
  return { verdictClass: 'correct', value: { expect_retrieved: t.expect_not_retrieved, expect_not_retrieved: t.expect_retrieved } };
}

/**
 * `shown`: what the confirmation page may show (no truth, no plant flag); `key`: the private answer key.
 * Plants are spread across classes (one class at a time, in a seeded order).
 */
export function plant(drafts, { share = PLANT_SHARE, seed = 3 } = {}) {
  const rand = rng(seed);
  const n = Math.round(drafts.length * share);
  const byClass = new Map();
  for (const d of shuffle(drafts, rand)) byClass.set(`${d.kind}/${d.verdictClass}`, [...(byClass.get(`${d.kind}/${d.verdictClass}`) ?? []), d]);
  const queues = shuffle([...byClass.values()], rand);
  const planted = new Set();
  for (let i = 0; planted.size < n && queues.some((q) => q.length); i += 1) {
    const q = queues[i % queues.length];
    if (q.length) planted.add(q.shift().id);
  }
  const key = {};
  const shown = drafts.map((d) => {
    const isPlant = planted.has(d.id);
    const proposed = isPlant ? wrongFor(d) : d.truth;
    key[d.id] = { planted: isPlant, truth: d.truth };
    const { truth, verdictClass, facts, ...visible } = d;
    void truth; void verdictClass;
    return { ...visible, facts, proposed, display: displayFor(d, proposed) };
  });
  return { shown, key };
}

/**
 * The owner's yes/no for one batch → anchor rows. Refused (no rows) unless at least MIN_CATCH of the
 * batch's planted answers were rejected. Non-planted "no" answers are returned as `rejected`.
 */
export function recordConfirmations({ shown, key, verdicts, now, model = DRAFT_MODEL }) {
  const missing = shown.filter((s) => !['yes', 'no'].includes(verdicts[s.id]?.verdict));
  if (missing.length) throw new Error(`${missing.length} unanswered item(s), e.g. ${missing[0].id}; answer every item before recording`);
  const plants = shown.filter((s) => key[s.id].planted);
  const caught = plants.filter((s) => verdicts[s.id].verdict === 'no').length;
  const catchRate = plants.length ? caught / plants.length : 1;
  const refused = catchRate < MIN_CATCH;
  const rejected = shown.filter((s) => !key[s.id].planted && verdicts[s.id].verdict === 'no')
    .map((s) => ({ id: s.id, note: verdicts[s.id].note ?? '' }));
  const rows = refused ? [] : shown.filter((s) => !key[s.id].planted && verdicts[s.id].verdict === 'yes').map((s) => {
    const truth = key[s.id].truth;
    return {
      id: s.id, kind: s.kind, verdictClass: truth.verdictClass, author: 'owner-confirmed',
      draft: { labels: 'code', text: model }, writtenAt: now,
      history: s.history, ask: s.ask, ...(s.entities ? { entities: s.entities } : {}),
      labels: [{ by: 'owner', verdictClass: truth.verdictClass, value: truth.value }],
      resolved: { verdictClass: truth.verdictClass, value: truth.value },
    };
  });
  return { rows, refused, caught, plantedTotal: plants.length, catchRate, rejected };
}
