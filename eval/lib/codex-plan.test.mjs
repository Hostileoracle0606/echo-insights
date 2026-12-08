import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { writeFileSync } from 'node:fs';
import test from 'node:test';

import { PlanLimitReached, PlanUnavailable } from './claude-plan.mjs';
import { createCodexRunner } from './codex-plan.mjs';
import { createJudgeRunner } from './judge-runner.mjs';

// A child double: records the spawn, writes `output` to the -o file, exits with `code`.
function fakeSpawn({ output, code = 0, stderr = '' }) {
  const calls = [];
  const spawnImpl = (cmd, args, opts) => {
    const child = new EventEmitter();
    child.stdout = new EventEmitter();
    child.stderr = new EventEmitter();
    let stdin = '';
    child.stdin = { write: (s) => { stdin += s; }, end: () => {
      calls.push({ cmd, args, opts, stdin });
      const out = args[args.indexOf('-o') + 1];
      if (output !== undefined) writeFileSync(out, typeof output === 'string' ? output : JSON.stringify(output));
      queueMicrotask(() => {
        if (stderr) child.stderr.emit('data', Buffer.from(stderr));
        child.emit('close', code);
      });
    } };
    return child;
  };
  return { spawnImpl, calls };
}

const schema = { type: 'object', properties: { a: { type: 'string' } }, required: ['a'], additionalProperties: false };

test('codex judges read-only, ephemerally, outside any repo, with the schema enforced', async () => {
  const { spawnImpl, calls } = fakeSpawn({ output: { a: 'x' } });
  const runner = createCodexRunner({ spawnImpl, env: { PATH: '/bin', HOME: '/h' } });
  assert.deepEqual((await runner.run({ system: 'SYSTEM', prompt: 'PROMPT', schema })).output, { a: 'x' });
  const { cmd, args, opts, stdin } = calls[0];
  assert.equal(cmd, 'codex');
  assert.equal(args[0], 'exec');
  for (const flag of ['--ephemeral', '--skip-git-repo-check', '--output-schema']) assert.ok(args.includes(flag), flag);
  assert.equal(args[args.indexOf('-s') + 1], 'read-only');
  assert.equal(args.at(-1), '-');
  assert.match(stdin, /SYSTEM[\s\S]*PROMPT/);
  assert.match(opts.cwd, /lumen-eval-codex-/);
});

test('the child never sees an OpenAI API key, so it runs on the ChatGPT plan', async () => {
  const { spawnImpl, calls } = fakeSpawn({ output: { a: 'x' } });
  await createCodexRunner({ spawnImpl, env: { PATH: '/bin', OPENAI_API_KEY: 'sk-secret' } }).run({ system: 's', prompt: 'p', schema });
  assert.equal('OPENAI_API_KEY' in calls[0].opts.env, false);
});

test('a usage limit is a PlanLimitReached; other failures are PlanUnavailable', async () => {
  const limited = fakeSpawn({ code: 1, stderr: "You've hit your usage limit. Try again later." });
  await assert.rejects(createCodexRunner({ spawnImpl: limited.spawnImpl, env: {} }).run({ system: 's', prompt: 'p', schema }), PlanLimitReached);
  const broken = fakeSpawn({ output: 'not json' });
  await assert.rejects(createCodexRunner({ spawnImpl: broken.spawnImpl, env: {} }).run({ system: 's', prompt: 'p', schema }), PlanUnavailable);
});

test('JUDGE_BACKEND picks the judge and names it, so grades from different judges never mix', () => {
  assert.equal(createJudgeRunner({ env: {} }).backend, 'claude');
  assert.equal(createJudgeRunner({ env: { JUDGE_BACKEND: 'codex' } }).backend, 'codex');
  assert.throws(() => createJudgeRunner({ env: { JUDGE_BACKEND: 'gemini' } }), /JUDGE_BACKEND/);
});
