// node eval/stages/gen/review-cli.mjs page   --split test [--smoke] [--per-family 10]
//   writes <split>/review.html and review-sample.json; open the page, mark items, download verdicts.
//   With --batch N: batch N (1-based, 50 items, proportional to family size, disjoint across batches)
//   is written to review-sample-batchN.json; record --batch N adds its tally to manifest.review.
// node eval/stages/gen/review-cli.mjs record --split test [--smoke] --verdicts ~/Downloads/review-verdicts.json
//   writes the tally into <split>/manifest.json (review.perFamily, review.wrongIds).
// --dir <split dir> replaces --split/--smoke (e.g. eval/alias/data/val, whose batches the alias build writes).
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

import { proportionalSample, recordReview, reviewPage, reviewSample } from './review.mjs';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '../../..');
const [command, ...args] = process.argv.slice(2);
const flag = (name) => { const i = args.indexOf(name); return i >= 0 ? args[i + 1] : undefined; };
const dir = flag('--dir') ? resolve(flag('--dir')) : join(root, 'eval/stages/data', args.includes('--smoke') ? 'smoke' : '', flag('--split') ?? 'test');
const loadRecords = () => readFileSync(join(dir, 'worlds.jsonl'), 'utf8').split('\n').filter(Boolean).map((l) => JSON.parse(l));

const manifestOf = () => (existsSync(join(dir, 'manifest.json')) ? JSON.parse(readFileSync(join(dir, 'manifest.json'), 'utf8')) : {});

if (command === 'page') {
  const batch = flag('--batch');
  const records = loadRecords();
  const sample = batch
    ? proportionalSample(records, { batch: 50, seed: 1, index: Number(batch), exclude: manifestOf().removedDuplicateQueries ?? [] })
    : reviewSample(records, { perFamily: Number(flag('--per-family') ?? 10), seed: 1 });
  writeFileSync(join(dir, batch ? `review-sample-batch${batch}.json` : 'review-sample.json'), `${JSON.stringify(sample, null, 2)}\n`);
  writeFileSync(join(dir, 'review.html'), reviewPage(sample));
  console.log(`review: ${sample.length} items → ${join(dir, 'review.html')}`);
} else if (command === 'record') {
  const batch = flag('--batch');
  const sample = JSON.parse(readFileSync(join(dir, batch ? `review-sample-batch${batch}.json` : 'review-sample.json'), 'utf8'));
  const verdicts = JSON.parse(readFileSync(flag('--verdicts'), 'utf8'));
  const tally = recordReview(sample, verdicts);
  const manifestPath = join(dir, 'manifest.json');
  const manifest = existsSync(manifestPath) ? JSON.parse(readFileSync(manifestPath, 'utf8')) : {};
  const prior = batch && manifest.review?.batches ? manifest.review : null;
  if (prior?.batches.includes(Number(batch))) throw new Error(`review: batch ${batch} is already recorded`);
  if (prior) {
    for (const [f, t] of Object.entries(tally.perFamily)) {
      const p = (prior.perFamily[f] ??= { ok: 0, wrong: 0, unreviewed: 0, of: 0 });
      for (const k of Object.keys(t)) p[k] += t[k];
    }
    manifest.review = { ...prior, reviewedAt: new Date().toISOString(), sampled: prior.sampled + sample.length, wrongIds: [...prior.wrongIds, ...tally.wrongIds], batches: [...prior.batches, Number(batch)] };
  } else {
    manifest.review = { reviewer: 'owner', reviewedAt: new Date().toISOString(), sampled: sample.length, ...tally, ...(batch ? { batches: [Number(batch)] } : {}) };
  }
  writeFileSync(manifestPath, `${JSON.stringify(manifest, null, 2)}\n`);
  console.log(`review: ${tally.wrongIds.length} marked wrong of ${sample.length}`);
} else {
  console.error('usage: review-cli.mjs page|record --split <split> [...]');
  process.exit(2);
}
