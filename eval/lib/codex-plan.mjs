// Codex as an eval judge, on the owner's ChatGPT plan through `codex exec`,
// never through the OpenAI API. Same interface as claude-plan.mjs's runner,
// so a grader can switch judges with JUDGE_BACKEND (judge-runner.mjs).
//
// Each call is isolated: OPENAI_API_KEY is removed (plan login only), the
// sandbox is read-only, the session is ephemeral, and it runs in an empty
// temp dir so no AGENTS.md or repo is read. The reply must match the schema
// (--output-schema) and is read from the -o file.
import { spawn } from 'node:child_process';
import { mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import { PlanLimitReached, PlanUnavailable } from './claude-plan.mjs';

const LIMIT = /usage limit|hit your (usage )?limit|limit reached|rate limit|quota/i;

function exec(spawnImpl, args, { env, cwd, stdin }) {
  return new Promise((resolve, reject) => {
    const child = spawnImpl('codex', args, { env, cwd, stdio: ['pipe', 'pipe', 'pipe'] });
    let stderr = '';
    child.stdout.on('data', () => {});
    child.stderr.on('data', (d) => { stderr += d; });
    child.on('error', (e) => reject(new PlanUnavailable(`codex CLI failed to start: ${e.message}`)));
    child.on('close', (code) => resolve({ code, stderr }));
    child.stdin.write(stdin);
    child.stdin.end();
  });
}

export function createCodexRunner({ spawnImpl = spawn, model, effort = 'medium', env = process.env } = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'lumen-eval-codex-'));
  const { OPENAI_API_KEY: _, ...childEnv } = env;
  let n = 0;
  return {
    async run({ system, prompt, schema }) {
      const id = ++n;
      const schemaPath = join(dir, `schema-${id}.json`);
      const outPath = join(dir, `out-${id}.json`);
      writeFileSync(schemaPath, JSON.stringify(schema));
      const args = [
        'exec', '--ephemeral', '--skip-git-repo-check', '-s', 'read-only',
        '--output-schema', schemaPath, '-o', outPath,
        ...(model ? ['-m', model] : []), '-c', `model_reasoning_effort="${effort}"`, '-',
      ];
      const stdin = `<instructions>\n${system}\n</instructions>\n\n${prompt}`;
      const { code, stderr } = await exec(spawnImpl, args, { env: childEnv, cwd: dir, stdin });
      if (code !== 0) {
        throw LIMIT.test(stderr) ? new PlanLimitReached(stderr.slice(-300)) : new PlanUnavailable(`codex CLI exited ${code}: ${stderr.slice(-200)}`);
      }
      let output;
      try {
        output = JSON.parse(readFileSync(outPath, 'utf8'));
      } catch {
        throw new PlanUnavailable('codex CLI returned no JSON matching the schema');
      }
      return { output, usage: {}, costNotional: 0 };
    },
  };
}
