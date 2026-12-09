// Two separate owner queues for an alias split (ruling R28):
//  (a) label-error review: proportionalSample over ALL kept cases (family = kind), batches of 50,
//      up to 200 (G7). Files review-sample-batchN.json + review.html, recorded with
//      `review-cli.mjs record --dir <split dir> --batch N`; the tally feeds the card's label-error gate.
//  (b) adjudication: the judge-vs-code-label disagreements (disagreements.json). Files
//      adjudication-batchN.json + adjudication.html; its outcome never feeds the label-error estimate.
// Both are regenerated from files on disk; no writer or judge calls.
import { existsSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

import { proportionalSample, reviewPage } from '../stages/gen/review.mjs';

const labelText = (r) => (r.expect === 'new' ? 'a new person' : r.expect === 'ambiguous' ? `can't tell which ${r.short}` : r.candidates.find((c) => c.id === r.expect)?.name ?? r.expect);

/** One review "record" (review.mjs shape) per case: the line is the question, the code label the answer. */
function asRecord(r, note = '') {
  return {
    world: { id: r.worldId, finalGraph: { entities: [] }, queries: [{ id: r.id, family: r.kind, intent: `code label: ${r.kind} → ${labelText(r)}${note}`, answer: labelText(r), answerable: true, gold: [] }] },
    written: { turns: r.candidates.map((c) => ({ session: 0, text: `known person: ${c.name} (${c.profile})` })), queries: [{ id: r.id, text: r.text }] },
  };
}

/** (a) Label-error batches over every kept case, proportional to kind, disjoint. */
export function labelReviewBatches(rows, { batches = 4, batch = 50, seed = 1 } = {}) {
  const records = rows.map((r) => asRecord(r));
  const out = [];
  for (let index = 1; index <= batches; index += 1) {
    const sample = proportionalSample(records, { batch, seed, index });
    if (!sample.length) break;
    out.push(sample);
  }
  return out;
}

/** (b) Adjudication batches: exactly the disagreement rows, each showing the judge's verdict. */
export function adjudicationBatches(rows, disagreements, { batch = 50 } = {}) {
  const byId = new Map(rows.map((r) => [r.id, r]));
  const records = disagreements.rows.filter((d) => byId.has(d.id)).map((d) => asRecord(byId.get(d.id), ` (judge said ${d.verdict}: ${d.reason})`));
  const seen = new Set();
  const out = [];
  for (let index = 1; seen.size < records.length && index <= records.length; index += 1) {
    const sample = proportionalSample(records, { batch, seed: 1, index }).filter((s) => !seen.has(s.queryId));
    if (!sample.length) continue;
    for (const s of sample) seen.add(s.queryId);
    out.push(sample);
  }
  return out;
}

const retitle = (html, title, intro) => html.replace(/<title>[^<]*<\/title>/, `<title>${title}</title>`).replace(/<h1>[^<]*<\/h1>/, `<h1>${title}</h1><p><b>${intro}</b></p>`);

/** Writes both queues into a built alias split dir and records them in its manifest. */
export function writeQueues(dir) {
  const rows = readFileSync(join(dir, 'cases.jsonl'), 'utf8').split('\n').filter(Boolean).map((l) => JSON.parse(l));
  for (const f of readdirSync(dir)) if (/^(review-sample-batch\d+|adjudication-batch\d+)\.json$|^(review|adjudication)\.html$/.test(f)) rmSync(join(dir, f));
  const label = labelReviewBatches(rows);
  label.forEach((s, i) => writeFileSync(join(dir, `review-sample-batch${i + 1}.json`), `${JSON.stringify(s, null, 2)}\n`));
  writeFileSync(join(dir, 'review.html'), retitle(reviewPage(label[0]), 'Alias label-error review (batch 1)',
    'Label-error review: a proportional sample of all cases. Mark wrong when the line does not support the code label. This tally is the label-error estimate.'));
  const manifestPath = join(dir, 'manifest.json');
  const manifest = JSON.parse(readFileSync(manifestPath, 'utf8'));
  manifest.labelReview = { source: 'all kept cases, proportionalSample by kind', batchSize: 50, batches: label.map((_, i) => `review-sample-batch${i + 1}.json`), page: 'review.html',
    record: `node eval/stages/gen/review-cli.mjs record --dir <this dir> --batch N --verdicts <file>` };
  const disPath = join(dir, 'disagreements.json');
  if (existsSync(disPath)) {
    const adj = adjudicationBatches(rows, JSON.parse(readFileSync(disPath, 'utf8')));
    adj.forEach((s, i) => writeFileSync(join(dir, `adjudication-batch${i + 1}.json`), `${JSON.stringify(s, null, 2)}\n`));
    if (adj.length) writeFileSync(join(dir, 'adjudication.html'), retitle(reviewPage(adj[0]), 'Alias adjudication: judge vs code label (batch 1)',
      'Adjudication only: rows where the Qwen judge disagreed with the code label. Decide who is right; wrong rows are regenerated, never edited. This does NOT feed the label-error estimate.'));
    manifest.adjudicationQueue = { source: 'disagreements.json', items: adj.flat().length, batches: adj.map((_, i) => `adjudication-batch${i + 1}.json`), page: adj.length ? 'adjudication.html' : null,
      note: 'judge-vs-code-label disagreements; outcome never feeds the label-error estimate; wrong rows are regenerated, never edited' };
  }
  delete manifest.reviewQueue;
  writeFileSync(manifestPath, `${JSON.stringify(manifest, null, 2)}\n`);
  return { label: label.map((b) => b.length), adjudication: manifest.adjudicationQueue?.items ?? 0 };
}

// node eval/alias/review.mjs <split dir>...: regenerate both queues from files on disk.
if (import.meta.url === `file://${process.argv[1]}`) {
  for (const dir of process.argv.slice(2)) console.log(dir, JSON.stringify(writeQueues(dir)));
}
