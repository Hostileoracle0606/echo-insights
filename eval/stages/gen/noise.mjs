// Seeded speech-style noise for written turns, applied by the build after
// write.mjs's checks pass (never inside the writer cache). About 30% of turns
// get fillers, restarts, run-on sentences, lowercase-without-punctuation or
// informal substitutions. Strings in `protect` (names and fact values) are kept
// byte for byte; only the text between them is touched.
import { validateTurns } from './write.mjs';

export const NOISE_RATE = 0.3;
const FILLERS = ['um', 'uh', 'like', 'you know', 'I mean'];
// Fixed substitution list: written form -> spoken form.
const SUBSTITUTIONS = [
  [/\bgoing to\b/gi, 'gonna'], [/\bwant to\b/gi, 'wanna'], [/\bkind of\b/gi, 'kinda'], [/\bsort of\b/gi, 'sorta'],
  [/\bbecause\b/gi, 'cuz'], [/\bgot to\b/gi, 'gotta'], [/\bdo not\b/gi, "don't"], [/\bI am\b/g, "I'm"], [/\bit is\b/gi, "it's"],
];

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
const pick = (rand, xs) => xs[Math.floor(rand() * xs.length)];
const escapeRe = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

/** Splits text into [{ text, keep }]; keep chunks are protected strings. */
function chunks(text, protect) {
  const strings = [...new Set(protect.filter(Boolean).map(String))].sort((a, b) => b.length - a.length);
  if (!strings.length) return [{ text, keep: false }];
  const re = new RegExp(strings.map(escapeRe).join('|'), 'gi');
  const out = [];
  let last = 0;
  for (const m of text.matchAll(re)) {
    if (m.index > last) out.push({ text: text.slice(last, m.index), keep: false });
    out.push({ text: m[0], keep: true });
    last = m.index + m[0].length;
  }
  if (last < text.length) out.push({ text: text.slice(last), keep: false });
  return out;
}
const mapFree = (parts, fn) => parts.map((p) => (p.keep ? p : { ...p, text: fn(p.text) }));
const join = (parts) => parts.map((p) => p.text).join('');

const OPS = {
  filler(parts, rand) {
    const f = pick(rand, FILLERS);
    const i = parts.findIndex((p) => !p.keep && /,\s|\.\s/.test(p.text));
    if (i >= 0 && rand() < 0.5) {
      const done = parts.map((p, j) => (j === i ? { ...p, text: p.text.replace(/([.,])\s/, `$1 ${f}, `) } : p));
      if (join(done) !== join(parts)) return done;
    }
    return [{ text: `${f}, `, keep: false }, ...parts];
  },
  restart(parts, rand) {
    const first = parts[0];
    const m = !first.keep && first.text.match(/^(\S+)(\s)/);
    if (m) return [{ text: first.text.replace(/^(\S+)/, `$1— $1`), keep: false }, ...parts.slice(1)];
    return [{ text: `${pick(rand, ['so', 'and', 'well'])}— `, keep: false }, ...parts];
  },
  runOn: (parts) => mapFree(parts, (t) => t.replace(/\.\s+([A-Z])/g, (_, c) => ` and ${c.toLowerCase()}`)),
  flat: (parts) => mapFree(parts, (t) => t.toLowerCase().replace(/[.,;:!?]/g, '')),
  substitute: (parts) => mapFree(parts, (t) => SUBSTITUTIONS.reduce((s, [re, to]) => s.replace(re, to), t)),
};
const OP_NAMES = Object.keys(OPS);

/** About 30% of turns are changed; the rest come back as they are. Deterministic per (seed, turn). */
export function speechNoise(turn, { seed = 0, protect = [] } = {}) {
  const rand = rng(fnv(`${seed}:${turn}`));
  if (rand() >= NOISE_RATE) return turn;
  let parts = chunks(turn, protect);
  const n = 1 + Math.floor(rand() * 2);
  const ops = [];
  while (ops.length < n) { const o = pick(rand, OP_NAMES); if (!ops.includes(o)) ops.push(o); }
  for (const o of ops) parts = OPS[o](parts, rand);
  const out = join(parts);
  return out === turn ? join(OPS.filler(chunks(turn, protect), rand)) : out;
}

/** What a turn must keep verbatim: its facts' names, person aliases and values. */
export function protectFor(world, turn) {
  const facts = new Map(world.sessions[turn.session - 1].facts.map((f) => [f.id, f]));
  const out = new Set();
  for (const fid of turn.factIds) {
    const f = facts.get(fid);
    if (!f) continue;
    for (const name of f.names) {
      out.add(name);
      const e = world.finalGraph.entities.find((x) => x.name === name);
      if (e?.type === 'person') for (const a of e.aliases) out.add(a);
    }
    if (f.value) out.add(String(f.value));
  }
  return [...out].filter((p) => p);
}

/**
 * Noises a world's turns after the writer's checks passed. Returns new turns (the
 * input is untouched); a noised turn carries noised: true. Re-checks the noised text
 * and throws if a protected string or a world check was lost.
 */
export function applyNoise(world, turns, seed, { noiseImpl = speechNoise } = {}) {
  const out = turns.map((t, i) => {
    const protect = protectFor(world, t);
    const id = `${world.id}-t${i + 1}`;
    const text = noiseImpl(t.text, { seed: `${seed}:${id}`, protect });
    if (text === t.text) return { ...t };
    for (const p of protect) if (t.text.includes(p) && !text.includes(p)) throw new Error(`noise broke ${id}: lost protected "${p}"`);
    return { ...t, text, noised: true };
  });
  const errors = validateTurns(world, out);
  if (errors.length) throw new Error(`noise broke ${world.id}: ${errors.slice(0, 3).join('; ')}`);
  return out;
}
