// The eval judge: Claude (default) or Codex, chosen by JUDGE_BACKEND. The
// runner carries `backend` and `model` so graders can record them and refuse
// to mix grades from different judges in one comparison.
import { createPlanRunner } from './claude-plan.mjs';
import { createCodexRunner } from './codex-plan.mjs';

export function createJudgeRunner({ env = process.env, ...options } = {}) {
  const backend = env.JUDGE_BACKEND ?? 'claude';
  if (backend === 'claude') {
    const model = options.model ?? 'opus';
    return { ...createPlanRunner({ ...options, model, env }), backend, model };
  }
  if (backend === 'codex') {
    // The Codex config's default model isn't available on a ChatGPT login; Codex sessions here run gpt-6-luna.
    const model = env.JUDGE_MODEL ?? options.codexModel ?? 'gpt-6-luna';
    return { ...createCodexRunner({ ...options, model, env }), backend, model };
  }
  throw new Error(`JUDGE_BACKEND must be claude or codex, not ${backend}`);
}
