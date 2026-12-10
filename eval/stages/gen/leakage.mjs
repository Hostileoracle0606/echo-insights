import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';

// Leakage and duplicate checks between benchmark splits.
// - near-duplicate: token-set Jaccard >= 0.8 (turns and questions)
// - shared 8-gram: any identical 8-word sequence (questions only; spoken filler
//   makes 8-grams between conversation turns common without being leakage)

export const normalize = (s) => String(s).toLowerCase().normalize('NFKD').replace(/[̀-ͯ]/g, '')
  .replace(/[^a-z0-9]+/g, ' ').trim();

const tokens = (s) => normalize(s).split(' ').filter(Boolean);

export function jaccard(a, b) {
  const A = new Set(tokens(a));
  const B = new Set(tokens(b));
  if (!A.size && !B.size) return 1;
  let inter = 0;
  for (const t of A) if (B.has(t)) inter += 1;
  return inter / (A.size + B.size - inter);
}

const grams = (s, n = 8) => {
  const t = tokens(s);
  const out = new Set();
  for (let i = 0; i + n <= t.length; i += 1) out.add(t.slice(i, i + n).join(' '));
  return out;
};

export function shared8gram(a, b) {
  const A = grams(a);
  for (const g of grams(b)) if (A.has(g)) return true;
  return false;
}

/** items: [{ id, kind: 'turn'|'query', text }]. Returns every cross-split collision. */
export function leakageReport(testItems, otherItems) {
  const report = [];
  const otherGrams = otherItems.filter((o) => o.kind === 'query').map((o) => ({ id: o.id, grams: grams(o.text) }));
  for (const t of testItems) {
    for (const o of otherItems) {
      if (jaccard(t.text, o.text) >= 0.8) report.push({ testId: t.id, otherId: o.id, reason: 'near-duplicate' });
    }
    if (t.kind !== 'query') continue;
    const mine = grams(t.text);
    for (const o of otherGrams) {
      if ([...mine].some((g) => o.grams.has(g)) && !report.some((r) => r.testId === t.id && r.otherId === o.id)) {
        report.push({ testId: t.id, otherId: o.id, reason: 'shared 8-gram' });
      }
    }
  }
  return report;
}

export const NEAR_DUPLICATE = 0.8;

/**
 * Duplicates within one split: an item is a duplicate when its text is identical (after normalize) to an
 * earlier item's, or near-identical (token Jaccard >= 0.8). items: [{ id, text }]. Returns
 * { n, duplicates: [{ id, of, reason: 'exact'|'near-duplicate' }], share } with share = duplicates / n.
 */
export function duplicateReport(items) {
  const kept = [];
  const exact = new Map();
  const duplicates = [];
  for (const item of items) {
    const norm = normalize(item.text);
    if (exact.has(norm)) { duplicates.push({ id: item.id, of: exact.get(norm), reason: 'exact' }); continue; }
    const set = new Set(tokens(item.text));
    let of = null;
    for (const k of kept) {
      let inter = 0;
      for (const t of set) if (k.set.has(t)) inter += 1;
      const union = set.size + k.set.size - inter;
      if ((union ? inter / union : 1) >= NEAR_DUPLICATE) { of = k.id; break; }
    }
    if (of) { duplicates.push({ id: item.id, of, reason: 'near-duplicate' }); continue; }
    exact.set(norm, item.id);
    kept.push({ id: item.id, set });
  }
  return { n: items.length, duplicates, share: items.length ? duplicates.length / items.length : 0 };
}

/** Keeps the first of any near-identical items (Jaccard >= 0.8) within one split. */
export function dedupe(items) {
  const kept = [];
  for (const item of items) if (!kept.some((k) => jaccard(k.text, item.text) >= 0.8)) kept.push(item);
  return kept;
}

// --- Held-out sets: memory-eval scenarios and the human anchor set ---
// Generated splits must stay clear of both: shared wording goes through
// leakageReport (near-duplicates, 8-grams), shared people through nameCollisions.

/** Runs of 2+ capitalised words, plus each adjacent word pair inside a longer run
 *  (a sentence-initial word such as "Met" can prefix a real name). */
export function fullNames(text) {
  const out = new Set();
  const runs = String(text).match(/\b[A-Z][a-zà-ÿ'’-]+(?:\s+[A-Z][a-zà-ÿ'’-]+)+/g) ?? [];
  for (const run of runs) {
    const w = run.split(/\s+/);
    out.add(w.join(' '));
    for (let i = 0; i + 2 <= w.length; i += 1) out.add(w.slice(i, i + 2).join(' '));
  }
  return [...out];
}

const uniq = (xs) => [...new Set(xs)];

/** -> [{ id, kind: 'turn'|'query', text, names }] over memory scenarios and anchor rows. */
export function heldOutItems({ memoryScenariosDir, anchorPath }) {
  const items = [];
  if (memoryScenariosDir && existsSync(memoryScenariosDir)) {
    for (const f of readdirSync(memoryScenariosDir).filter((x) => x.endsWith('.json')).sort()) {
      const scn = JSON.parse(readFileSync(join(memoryScenariosDir, f), 'utf8'));
      const sid = scn.id ?? f.replace(/\.json$/, '');
      (scn.sessions ?? []).forEach((s, si) => (s.turns ?? []).forEach((text, ti) => {
        items.push({ id: `memory:${sid}:s${si + 1}t${ti + 1}`, kind: 'turn', text, names: fullNames(text) });
      }));
      (scn.probes ?? []).forEach((p, pi) => {
        const given = (p.expect_retrieved ?? []).filter((x) => /^\S+\s+\S+/.test(x) && /^[A-Z]/.test(x));
        items.push({ id: `memory:${sid}:p${pi + 1}`, kind: 'query', text: p.ask, names: uniq([...fullNames(p.ask), ...given]) });
      });
    }
  }
  if (anchorPath && existsSync(anchorPath)) {
    const rows = readFileSync(anchorPath, 'utf8').split('\n').filter((l) => l.trim()).map((l) => JSON.parse(l));
    for (const r of rows) {
      const given = (r.entities ?? []).map((e) => e.name).filter((n) => /\S\s+\S/.test(n));
      (r.history ?? []).forEach((h) => (h.turns ?? []).forEach((text, ti) => {
        items.push({ id: `anchor:${r.id}:s${h.session}t${ti + 1}`, kind: 'turn', text, names: uniq([...fullNames(text), ...given]) });
      }));
      items.push({ id: `anchor:${r.id}:ask`, kind: 'query', text: r.ask, names: uniq([...fullNames(r.ask), ...given]) });
    }
  }
  return items;
}

/** items: [{ id, names }] (the full names a generated world uses). A full
 *  (two-part or longer) name shared with a held-out item is a collision; a first
 *  name alone never is. */
export function nameCollisions(items, heldOut) {
  const multi = (n) => tokens(n).length >= 2;
  const byName = new Map();
  for (const h of heldOut) for (const n of h.names ?? []) if (multi(n)) { const k = normalize(n); if (!byName.has(k)) byName.set(k, h.id); }
  const out = [];
  for (const it of items) {
    for (const n of uniq((it.names ?? []).filter(multi))) {
      const other = byName.get(normalize(n));
      if (other) out.push({ testId: it.id, otherId: other, name: n });
    }
  }
  return out;
}

/** Collisions per query template: { [template]: count }. Non-query test ids are skipped. */
export function leakageByTemplate(report, records) {
  const template = new Map(records.flatMap((r) => r.world.queries.map((q) => [q.id, q.template])));
  const out = {};
  for (const r of report) {
    const t = template.get(r.testId);
    if (t) out[t] = (out[t] ?? 0) + 1;
  }
  return out;
}
