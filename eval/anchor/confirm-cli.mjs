// node eval/anchor/confirm-cli.mjs draft [--memory-worlds 48] [--alias-worlds 12] [--budget 500] [--seed 7]
//   Builds anchor-pool worlds, has Gemini write the wording (GEMINI_API_KEY, paid key, call budget), decides every
//   answer in code, plants ~10% wrong answers, and writes eval/anchor/drafts/{items.json, key.json, confirm-batchN.html}.
// node eval/anchor/confirm-cli.mjs record --batch N --verdicts ~/Downloads/anchor-batchN-verdicts.json
//   Checks the planted answers you rejected (at least 90% needed) and appends your confirmed rows to eval/anchor/anchor.jsonl.
import { existsSync, readFileSync, writeFileSync, mkdirSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

import { makeWorld } from '../stages/gen/world.mjs';
import { writeWorld, WorldDropped } from '../stages/gen/write.mjs';
import { aliasCases, writeAliasWorld } from '../alias/cases.mjs';
import { createGeminiRunner } from '../lib/gemini-runner.mjs';
import { DRAFT_MODEL, aliasDrafts, memoryDrafts, plant, selectBalanced } from './draft.mjs';
import { recordBatch, saveDrafts } from './confirm.mjs';
import { loadAnchor, validateAnchor } from './schema.mjs';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '../..');
const dir = join(root, 'eval/anchor/drafts');
const anchorPath = join(root, 'eval/anchor/anchor.jsonl');
const args = process.argv.slice(2);
const flag = (name, dflt) => { const i = args.indexOf(name); return i >= 0 ? args[i + 1] : dflt; };
const FAMILIES = ['temporal_change', 'contradiction', 'distractor', 'ambiguity', 'unanswerable'];
const TARGETS = { memory: { correct: 23, stale: 23, abstain: 23 }, alias: { same: 18, pick: 18, new: 18, ambiguous: 18 } };

async function draft() {
  mkdirSync(dir, { recursive: true });
  const cachePath = join(dir, 'writer-cache.json');
  const cache = new Map(existsSync(cachePath) ? Object.entries(JSON.parse(readFileSync(cachePath, 'utf8'))) : []);
  const saveCache = () => writeFileSync(cachePath, `${JSON.stringify(Object.fromEntries(cache), null, 0)}\n`);
  const runner = createGeminiRunner({ model: DRAFT_MODEL, budget: Number(flag('--budget', 500)) });
  const memWorlds = Number(flag('--memory-worlds', 48));
  const aliasWorlds = Number(flag('--alias-worlds', 12));
  const drafts = [];
  let dropped = 0;
  try {
    for (let i = 0; i < memWorlds; i += 1) {
      const world = makeWorld({ seed: 40001 + i, split: 'anchor', families: FAMILIES });
      let written;
      try { written = await writeWorld({ world, runner, cache, family: 'google' }); } catch (e) { if (e instanceof WorldDropped) { dropped += 1; continue; } throw e; }
      drafts.push(...memoryDrafts(world, written));
      if (i < aliasWorlds) {
        const cases = aliasCases(world);
        const out = await writeAliasWorld({ world, cases, runner, cache, family: 'google' });
        drafts.push(...aliasDrafts(world, cases, out));
      }
      saveCache();
      process.stdout.write(`\rworld ${i + 1}/${memWorlds}, Gemini calls ${runner.calls()}`);
    }
  } finally { saveCache(); }
  process.stdout.write('\n');
  const items = selectBalanced(drafts, TARGETS, Number(flag('--seed', 7)));
  const { shown, key } = plant(items);
  const { version, batches } = saveDrafts({ dir, shown, key });
  const planted = Object.values(key).filter((k) => k.planted).length;
  console.log(`drafts ${version}: ${shown.length} items in ${batches} batches (${planted} planted), ${dropped} worlds dropped, ${runner.calls()} Gemini calls`);
  console.log(`open eval/anchor/drafts/confirm-batch1.html, then: node eval/anchor/confirm-cli.mjs record --batch 1 --verdicts <downloaded file>`);
}

function record() {
  const batch = Number(flag('--batch'));
  const verdictsPath = flag('--verdicts');
  if (!batch || !verdictsPath) { console.error('usage: record --batch N --verdicts <file>'); process.exit(2); }
  const out = recordBatch({ dir, batch, verdictsPath: resolve(verdictsPath.replace(/^~/, process.env.HOME)), anchorPath });
  if (out.refused) {
    console.log(`batch ${batch}: refused. You rejected ${out.caught} of ${out.plantedTotal} planted wrong answers (at least 90% needed). Re-read the batch and record it again.`);
    process.exit(1);
  }
  console.log(`batch ${batch}: recorded ${out.rows.length} rows; caught ${out.caught}/${out.plantedTotal} planted answers.`);
  if (out.rejected.length) console.log(`you said no to ${out.rejected.length} unplanted answer(s): ${out.rejected.map((r) => r.id).join(', ')} (left out; they'll be re-drafted)`);
  const notes = validateAnchor(loadAnchor(anchorPath));
  if (notes.length) console.log(`anchor.jsonl notes (balance is expected to settle once all batches are in):\n  ${notes.slice(0, 6).join('\n  ')}`);
}

const cmd = args[0];
if (cmd === 'draft') await draft();
else if (cmd === 'record') record();
else { console.error('usage: node eval/anchor/confirm-cli.mjs draft | record --batch N --verdicts <file>'); process.exit(2); }
