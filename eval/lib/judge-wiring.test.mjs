// The eval runners (eval/memory/run.ts, eval/stages/run.ts) need a local stack and plan calls, so their
// judge wiring is checked on the source: planted errors are judged uncached on every run (B3), the rubric
// hash covers the judge-side code (B2b), and each judged number carries its own judge kind's status (B4).
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';

const src = (p) => readFileSync(new URL(p, import.meta.url), 'utf8');
const memory = src('../memory/run.ts');
const stages = src('../stages/run.ts');

test('B3: planted items are never served from the persistent judge cache', () => {
  assert.doesNotMatch(memory, /plantedItems\([^)]*\)[^\n]*memoryJudgeOne\(item, true\)/);
  assert.match(memory, /plantedItems\("memory"[^\n]*memoryJudgeOne\(item, false\)/);
  const plantedLoop = stages.slice(stages.indexOf('plantedItems("stage"'), stages.indexOf('plantedCheck(verdicts)'));
  assert.ok(plantedLoop.length > 0);
  assert.doesNotMatch(plantedLoop, /cacheFor\(/);
  assert.match(plantedLoop, /judgeAnswer\(x\.runner, noCache, a\)/);
});

test('B2b: both runners hash the input template, verdict mapping and rubric version into the rubric', () => {
  assert.match(memory, /rubricHash\(SYSTEM_PROMPT, PROBE_SCHEMA, \{ template: \[probeInput, asMemoryProbe\], verdict: \[normalizeProbeVerdict, memoryVerdict\], version: RUBRIC_VERSION \}\)/);
  assert.match(stages, /rubricHash\(JUDGE_SYSTEM, JUDGE_SCHEMA, \{ template: \[judgeAnswer, asStageAnswer\], verdict: \[stageVerdict, finalCorrect\], version: JUDGE_RUBRIC_VERSION \}\)/);
});

test('B4: judged numbers take their own judge kind status, and no metric label says Claude-judged', () => {
  assert.doesNotMatch(stages, /Claude-judged/);
  assert.match(stages, /typedRelationName\(plan\.roles\.judges\)/);
  assert.match(stages, /"stage-relation": exploratoryByKind\(/);
  assert.match(stages, /exploratory: judgedStatus\[judgeKindOf\(name\)\]/);
  for (const k of ['memory-brief', 'memory-status', 'memory-order', 'memory-ambiguity']) assert.ok(memory.includes(`"${k}"`), k);
  assert.match(memory, /exploratoryByVerdict/);
});
