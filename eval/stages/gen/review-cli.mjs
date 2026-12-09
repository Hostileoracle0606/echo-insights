// node eval/stages/gen/review-cli.mjs page   --split test [--smoke] [--per-family 10]
//   writes <split>/review.html and review-sample.json; open the page, mark items, download verdicts.
//   With --batch N: batch N (1-based, 50 items, proportional to family size, disjoint across batches)
//   is written to review-sample-batchN.json and review-batchN.html; record --batch N adds its tally to manifest.review.
// node eval/stages/gen/review-cli.mjs record --split test [--smoke] --verdicts ~/Downloads/review-verdicts.json
//   writes the tally into <split>/manifest.json (review.perFamily, review.wrongIds).
// Every sample file carries the manifest.version it was drawn from; record refuses a sample from another version.
// --dir <split dir> replaces --split/--smoke (e.g. eval/alias/data/val). An alias split (cases.jsonl, no
// worlds.jsonl) gets its queues and one page per batch from eval/alias/review.mjs writeQueues.
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

import { applyReview, batchDoc, proportionalSample, reviewPage, reviewSample } from './review.mjs';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '../../..');
const [command, ...args] = process.argv.slice(2);
const flag = (name) => { const i = args.indexOf(name); return i >= 0 ? args[i + 1] : undefined; };
const dir = flag('--dir') ? resolve(flag('--dir')) : join(root, 'eval/stages/data', args.includes('--smoke') ? 'smoke' : '', flag('--split') ?? 'test');
const loadRecords = () => readFileSync(join(dir, 'worlds.jsonl'), 'utf8').split('\n').filter(Boolean).map((l) => JSON.parse(l));
const isAlias = () => existsSync(join(dir, 'cases.jsonl')) && !existsSync(join(dir, 'worlds.jsonl'));

const manifestPath = join(dir, 'manifest.json');
const manifestOf = () => (existsSync(manifestPath) ? JSON.parse(readFileSync(manifestPath, 'utf8')) : {});

if (command === 'page' && isAlias()) {
  const { writeQueues } = await import('../../alias/review.mjs');
  const q = writeQueues(dir);
  console.log(`review: alias queues in ${dir}: label-error batches ${q.label.join('+')} (review-batchN.html), adjudication ${q.adjudication} items (adjudication-batchN.html)`);
} else if (command === 'page') {
  const batch = flag('--batch');
  const records = loadRecords();
  const manifest = manifestOf();
  const sample = batch
    ? proportionalSample(records, { batch: 50, seed: 1, index: Number(batch), exclude: manifest.removedDuplicateQueries ?? [] })
    : reviewSample(records, { perFamily: Number(flag('--per-family') ?? 10), seed: 1 });
  const page = batch ? `review-batch${batch}.html` : 'review.html';
  writeFileSync(join(dir, batch ? `review-sample-batch${batch}.json` : 'review-sample.json'), `${JSON.stringify(batchDoc(manifest.version, sample), null, 2)}\n`);
  writeFileSync(join(dir, page), reviewPage(sample));
  console.log(`review: ${sample.length} items from ${manifest.version} → ${join(dir, page)}`);
} else if (command === 'record') {
  const batch = flag('--batch');
  const doc = JSON.parse(readFileSync(join(dir, batch ? `review-sample-batch${batch}.json` : 'review-sample.json'), 'utf8'));
  const verdicts = JSON.parse(readFileSync(flag('--verdicts'), 'utf8'));
  const { manifest, tally, sample } = applyReview(manifestOf(), doc, verdicts, { batch });
  writeFileSync(manifestPath, `${JSON.stringify(manifest, null, 2)}\n`);
  console.log(`review: ${tally.wrongIds.length} marked wrong of ${sample.length} (${manifest.version})`);
} else {
  console.error('usage: review-cli.mjs page|record --split <split> [...]');
  process.exit(2);
}
