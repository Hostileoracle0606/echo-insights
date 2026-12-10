// Second-labeller sampling and inter-annotator agreement.

function mulberry32(seed) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function canon(v) {
  if (Array.isArray(v)) return `[${v.map(canon).join(',')}]`;
  if (v && typeof v === 'object') return `{${Object.keys(v).sort().map((k) => `${JSON.stringify(k)}:${canon(v[k])}`).join(',')}}`;
  return JSON.stringify(v);
}

/** Seeded sample of n ids, spread round-robin across (kind, verdictClass) buckets. */
export function sampleForSecond(rows, { n = 40, seed = 7 } = {}) {
  const rnd = mulberry32(seed);
  const buckets = new Map();
  for (const r of [...rows].sort((a, b) => (a.id < b.id ? -1 : 1))) {
    const k = `${r.kind}/${r.verdictClass}`;
    if (!buckets.has(k)) buckets.set(k, []);
    buckets.get(k).push(r.id);
  }
  const lists = [...buckets.keys()].sort().map((k) => {
    const l = buckets.get(k);
    for (let i = l.length - 1; i > 0; i--) { const j = Math.floor(rnd() * (i + 1)); [l[i], l[j]] = [l[j], l[i]]; }
    return l;
  });
  const out = [];
  for (let i = 0; out.length < n && lists.some((l) => i < l.length); i++) {
    for (const l of lists) if (i < l.length && out.length < n) out.push(l[i]);
  }
  return out;
}

/**
 * Cohen's kappa over the verdict classes of rows carrying both an owner and a second label.
 * valueAgreement is reported separately (labels' values compared as canonical JSON).
 */
export function interAnnotator(rows) {
  const pairs = [];
  for (const r of rows) {
    const o = r.labels?.find((l) => l.by === 'owner');
    const s = r.labels?.find((l) => l.by === 'second');
    if (o && s) pairs.push({ id: r.id, a: o.verdictClass, b: s.verdictClass, va: canon(o.value), vb: canon(s.value) });
  }
  const n = pairs.length;
  if (n === 0) return { kappa: null, rawAgreement: null, valueAgreement: null, n: 0, disagreements: [] };
  const disagreements = pairs.filter((p) => p.a !== p.b).map((p) => p.id);
  const po = (n - disagreements.length) / n;
  const valueAgreement = pairs.filter((p) => p.va === p.vb).length / n;
  const ca = {}; const cb = {};
  for (const p of pairs) { ca[p.a] = (ca[p.a] ?? 0) + 1; cb[p.b] = (cb[p.b] ?? 0) + 1; }
  let pe = 0;
  for (const k of Object.keys(ca)) pe += (ca[k] / n) * ((cb[k] ?? 0) / n);
  const kappa = pe >= 1 ? (po === 1 ? 1 : 0) : (po - pe) / (1 - pe);
  return { kappa, rawAgreement: po, valueAgreement, n, disagreements };
}
