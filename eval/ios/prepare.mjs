// The LongMemEval slice as plain sessions for the Dart harness (same selection as eval/longmemeval):
//   node eval/ios/prepare.mjs <longmemeval_oracle.json> <out.json> [update=20] [abstain=10]
import { readFileSync, writeFileSync } from 'node:fs';
import { selectSlice, toScenario } from '../longmemeval/slice.mjs';

const [data, out, update = '20', abstain = '10'] = process.argv.slice(2);
const items = selectSlice(JSON.parse(readFileSync(data, 'utf8')), { update: Number(update), abstain: Number(abstain) })
  .map((x) => ({ questionId: x.question_id, question: x.question, sessions: toScenario(x).sessions }));
writeFileSync(out, `${JSON.stringify(items, null, 2)}\n`);
console.log(`wrote ${items.length} questions to ${out}`);
