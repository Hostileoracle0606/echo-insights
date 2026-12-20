// Owner review of generated labels: a stratified sample, a self-contained
// local page to mark each item, and a tally recorded in the split manifest.
// Claude wrote the language, so a person checks it; items marked wrong are
// regenerated, never edited.

function rng(seed) {
  let a = seed >>> 0;
  return () => { a = (a + 0x6d2b79f5) >>> 0; let t = a; t = Math.imul(t ^ (t >>> 15), t | 1); t ^= t + Math.imul(t ^ (t >>> 7), t | 61); return ((t ^ (t >>> 14)) >>> 0) / 4294967296; };
}

function collectItems(records, rand) {
  const items = [];
  for (const { world, written } of records) {
    const names = new Map(world.finalGraph.entities.map((e) => [e.id, e.name]));
    const text = new Map(written.queries.map((q) => [q.id, q.text]));
    for (const q of world.queries) {
      if (!text.has(q.id)) continue;
      items.push({
        worldId: world.id, queryId: q.id, family: q.family, intent: q.intent,
        turns: written.turns.map((t) => ({ session: t.session, text: t.text })),
        question: text.get(q.id), answer: q.answer, answerable: q.answerable,
        gold: q.gold.map((g) => ({ name: names.get(g.entityId) ?? g.entityId, relevance: g.relevance })),
        sortKey: rand(),
      });
    }
  }
  return items.sort((a, b) => a.sortKey - b.sortKey);
}

/** records: worlds.jsonl rows ({ world, written }). */
export function reviewSample(records, { perFamily = 10, seed = 1 } = {}) {
  const byFamily = new Map();
  for (const item of collectItems(records, rng(seed))) {
    const list = byFamily.get(item.family) ?? [];
    if (list.length < perFamily) list.push(item);
    byFamily.set(item.family, list);
  }
  return [...byFamily.values()].flat().map(({ sortKey, ...item }) => item);
}

/**
 * Batch `index` (1-based) of a sample proportional to kept counts per family
 * (largest remainder, at least one per family). `exclude` lists removed query ids
 * (manifest.removedDuplicateQueries); they are neither sampled nor counted. Each family's items are shuffled
 * once with the seed and batches take consecutive slices, so batches never overlap.
 */
export function proportionalSample(records, { batch = 50, seed = 1, index = 1, exclude = [] } = {}) {
  const removed = new Set(exclude);
  const byFamily = new Map();
  for (const item of collectItems(records, rng(seed))) {
    if (removed.has(item.queryId)) continue;
    if (!byFamily.has(item.family)) byFamily.set(item.family, []);
    byFamily.get(item.family).push(item);
  }
  const families = [...byFamily.keys()].sort();
  const total = families.reduce((n, f) => n + byFamily.get(f).length, 0);
  const alloc = new Map();
  const rem = [];
  for (const f of families) {
    const exact = (byFamily.get(f).length / total) * batch;
    alloc.set(f, Math.max(1, Math.floor(exact)));
    rem.push({ f, frac: exact - Math.floor(exact) });
  }
  let used = [...alloc.values()].reduce((a, b) => a + b, 0);
  rem.sort((a, b) => b.frac - a.frac || a.f.localeCompare(b.f));
  for (let i = 0; used < batch && i < rem.length * batch; i++, used++) alloc.set(rem[i % rem.length].f, alloc.get(rem[i % rem.length].f) + 1);
  const bySize = [...families].sort((a, b) => alloc.get(b) - alloc.get(a));
  for (let i = 0; used > batch && i < 1000; i++) {
    const f = bySize.find((g) => alloc.get(g) > 1);
    if (!f) break;
    alloc.set(f, alloc.get(f) - 1); used -= 1;
  }
  const out = [];
  for (const f of families) {
    const n = alloc.get(f);
    out.push(...byFamily.get(f).slice((index - 1) * n, index * n));
  }
  return out.map(({ sortKey, ...item }) => item);
}

export function recordReview(sample, verdicts) {
  const ids = new Set(sample.map((s) => s.queryId));
  for (const [id, v] of Object.entries(verdicts)) {
    if (!ids.has(id)) throw new Error(`review: ${id} is not in the sample`);
    if (!['ok', 'wrong'].includes(v?.verdict)) throw new Error(`review: ${id} has verdict "${v?.verdict}"; use ok or wrong`);
  }
  const perFamily = {};
  const wrongIds = [];
  for (const s of sample) {
    const v = verdicts[s.queryId];
    const f = (perFamily[s.family] ??= { ok: 0, wrong: 0, unreviewed: 0, of: 0 });
    f.of += 1;
    if (!v) f.unreviewed += 1;
    else if (v.verdict === 'ok') f.ok += 1;
    else { f.wrong += 1; wrongIds.push(s.queryId); }
  }
  return { perFamily, wrongIds };
}

/** A self-contained page: open the file in a browser, mark items, download the verdicts JSON. */
export function reviewPage(sample) {
  const data = JSON.stringify(sample).replace(/</g, '\\u003c');
  return `<!doctype html><meta charset="utf-8"><title>Lumen benchmark review</title>
<style>body{font:15px/1.5 system-ui;max-width:820px;margin:24px auto;padding:0 16px;color:#1d1d1f}
.item{border:1px solid #ddd;border-radius:8px;padding:12px 16px;margin:16px 0}.turn{color:#444;margin:4px 0}
.q{font-weight:600;margin-top:8px}.meta{font-size:13px;color:#666}label{margin-right:16px}
textarea{width:100%;min-height:40px}button{font:inherit;padding:8px 14px}</style>
<h1>Benchmark review</h1>
<p><b>Synthetic data.</b> No real user wrote any of this. For each item, check that the conversation states what the labels assume, and that the question asks for the labelled answer. Mark <i>wrong</i> if either fails.</p>
<div id="items"></div><button id="dl">Download verdicts</button>
<script>
const sample = ${data};
const root = document.getElementById('items');
for (const s of sample) {
  const el = document.createElement('div'); el.className = 'item';
  const h = document.createElement('div'); h.className = 'meta'; h.textContent = s.family + ' · ' + s.queryId + ' · intent: ' + s.intent; el.append(h);
  for (const t of s.turns) { const p = document.createElement('div'); p.className = 'turn'; p.textContent = 'Session ' + t.session + ': ' + t.text; el.append(p); }
  const q = document.createElement('div'); q.className = 'q'; q.textContent = 'Q: ' + s.question; el.append(q);
  const g = document.createElement('div'); g.className = 'meta';
  g.textContent = 'Expected answer: ' + s.answer + (s.answerable ? '' : ' (unanswerable)') + ' · memories to retrieve: ' + (s.gold.map(x => x.name + (x.relevance === 2 ? ' (answers it)' : ' (needed)')).join(', ') || 'none');
  el.append(g);
  for (const v of ['ok', 'wrong']) { const l = document.createElement('label'); const r = document.createElement('input'); r.type = 'radio'; r.name = s.queryId; r.value = v; l.append(r, ' ' + v); el.append(l); }
  const n = document.createElement('textarea'); n.placeholder = 'Note (optional)'; n.dataset.id = s.queryId; el.append(n);
  root.append(el);
}
document.getElementById('dl').onclick = () => {
  const out = {};
  for (const s of sample) {
    const r = document.querySelector('input[name="' + s.queryId + '"]:checked');
    if (r) out[s.queryId] = { verdict: r.value, note: document.querySelector('textarea[data-id="' + s.queryId + '"]').value };
  }
  const a = document.createElement('a'); a.href = URL.createObjectURL(new Blob([JSON.stringify(out, null, 2)], { type: 'application/json' }));
  a.download = 'review-verdicts.json'; a.click();
};
</script>
`;
}

/** A review or adjudication batch file: the items plus the manifest.version they were sampled from. */
export function batchDoc(version, items, extra = {}) {
  if (typeof version !== 'string' || !version) throw new Error('review: the manifest has no version; rebuild the split before sampling');
  return { version, ...extra, items };
}

/** The items of a batch file, only when it was sampled from `version` (the split's current manifest.version). */
export function batchItems(doc, version, what = 'batch') {
  const from = Array.isArray(doc) ? null : doc?.version ?? null;
  if (!from) throw new Error(`review: ${what} has no version stamp; regenerate it from the current split (review-cli page)`);
  if (from !== version) throw new Error(`review: ${what} was sampled from ${from}, but this split is now ${version ?? 'unversioned'}; regenerate the batch`);
  return doc.items;
}

/**
 * Adds one recorded batch (or the single sample) to manifest.review. Refuses a batch sampled from
 * another version, and a batch number already recorded. Returns { manifest, tally, sample }.
 */
export function applyReview(manifest, doc, verdicts, { batch, now = new Date().toISOString() } = {}) {
  const sample = batchItems(doc, manifest.version, batch ? `batch ${batch}` : 'the review sample');
  const tally = recordReview(sample, verdicts);
  const prior = batch && manifest.review?.batches ? manifest.review : null;
  if (prior && prior.version && prior.version !== manifest.version) throw new Error(`review: manifest.review belongs to ${prior.version}, not ${manifest.version}`);
  if (prior?.batches.includes(Number(batch))) throw new Error(`review: batch ${batch} is already recorded`);
  const out = { ...manifest };
  if (prior) {
    const perFamily = JSON.parse(JSON.stringify(prior.perFamily));
    for (const [f, t] of Object.entries(tally.perFamily)) {
      const p = (perFamily[f] ??= { ok: 0, wrong: 0, unreviewed: 0, of: 0 });
      for (const k of Object.keys(t)) p[k] += t[k];
    }
    out.review = { ...prior, perFamily, version: manifest.version, reviewedAt: now, sampled: prior.sampled + sample.length, wrongIds: [...prior.wrongIds, ...tally.wrongIds], batches: [...prior.batches, Number(batch)] };
  } else {
    out.review = { reviewer: 'owner', version: manifest.version, reviewedAt: now, sampled: sample.length, ...tally, ...(batch ? { batches: [Number(batch)] } : {}) };
  }
  return { manifest: out, tally, sample };
}
