# Synthetic Data QA Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Stop Lumen's synthetic eval and training data from becoming an echo chamber: separate model families per row, gate judges on locked calibration and planted errors, anchor every metric to balanced human-written cases, catch filter skew, test fidelity to real speech, version datasets immutably, and prove the gate rejects bad data.

**Architecture:** The JS eval harness (`eval/`) owns roles, judging, calibration, leakage, speech noise, versioning, the anchor set, canaries and the gate. A new Python package (`ml/dataqa/`) owns data cards, label-error estimates, diversity, skew and drift statistics, fidelity, and the tool integrations (NeMo Data Designer, SynthTextEval), behind interfaces we define so either tool can be swapped for a fallback. `npm run data:check` runs every check over a split version; canary fixtures prove it fails where it should.

**Tech Stack:** Node 20 (`node:test`, vite-node), Python 3.12 with uv, pytest and scipy, NeMo Data Designer (pinned in Task 2), SynthTextEval (pinned in Task 2), Ollama with a Qwen model as the second-opinion judge, pinned `Supabase/gte-small@93b36ff09519291b77d6000d2e86bd8565378086`.

**Spec:** `docs/superpowers/specs/2026-12-02-synthetic-data-qa-design.md` (revised 2026-12-07)

## Global Constraints

- Claude only through Claude Code headless on the owner's plan (`eval/lib/claude-plan.mjs`), never the API. Codex only through `eval/lib/codex-plan.mjs` on the owner's plan.
- Gemini on the paid key, under a $5 cap for this plan. Local Supabase only.
- No user data in any dataset. The consented reference (Task 9) never leaves the owner's machine, is never committed, never sent to a model, and is denied to agents by a permission rule; only aggregate style numbers are recorded.
- Every Python and npm dependency pinned to an exact version.
- Family names, exactly: `anthropic`, `openai`, `google`, `alibaba`, `human`, `code`.
- Writer shares: 80% `anthropic`, 20% `openai`. Speech noise on 30% of turns.
- Anchor: 120 cases (60 `memory`, 60 `alias`), verdict classes balanced (memory thirds; alias quarters); a second labeller on a random 40.
- Judge gate (per kind, n ≥ 60): kappa ≥ 0.7, bootstrap 95% lower bound ≥ 0.5, same-answer consistency ≥ 0.95, planted-error catch rate ≥ 0.90; rubric hash locked before calibration.
- Label error: proportional review in batches of 50 with early stopping, max 200; test and val gate on pooled Wilson 95% upper bound < 5%; train reports only; no review → `unreviewed` fails.
- Depth: training labels `labelDepth` 0; `inputDepth` any when produced by the production pipeline (recorded); teacher labels only mixed with depth-0 gold.
- Skew and drift: a family losing > 2× the split's overall loss rate alarms; scalar metrics on equal-size subsamples (200 repeats); multinomial tests skip expected counts < 5; Holm at family-wise α = 0.05; a build fails only when the same check also flagged the previous build; fewer than 20 rows → `insufficient`.
- Dataset versions are immutable: `<split>@<first 12 hex of sha256(worlds.jsonl)>`.

## Review Focus

1. A split built before this plan has no lineage or review: checks report `unknown lineage` and `unreviewed` and fail, never pass silently. (Tasks 3, 12)
2. The Codex judge fails mid-run: the run stops; nothing falls back to Claude or to an uncalibrated judge. (Task 4)
3. An anchor case reuses a full name from a generated split: leakage reports it. (Task 7)
4. A split under 20 rows, or a category with expected count under 5: `insufficient` or skipped, never pass or alarm. (Task 8)
5. Ollama isn't running: the QA run fails loudly instead of marking every row as passed. (Task 10)

## Data location

`main` holds only the smoke split (`eval/stages/data/smoke/test/`). The train, val and test splits are on `feat/reranker` (commit `0abbc81` and earlier). Tests use fixtures and the smoke split; full runs take `--data-root` pointing at a checkout of `feat/reranker`'s `eval/stages/data`. The consented reference lives at `LUMEN_FIDELITY_REFERENCE` (default `~/.lumen/fidelity-reference/`).

---

### Task 1: Branch with the Codex judge

**Files:** bring in from `5b50747`: `eval/lib/codex-plan.mjs`, `eval/lib/codex-plan.test.mjs`, `eval/lib/judge-runner.mjs` (leave out its `ml/embedding/validation/*` changes).

**Interfaces:**
- Produces: `createJudgeRunner({ env }) -> { backend: 'claude'|'codex', model: string, ...runner }` (unchanged from `5b50747`).

- [ ] **Step 1:** `git switch -c data/synthetic-qa origin/main`, then `git checkout 5b50747 -- eval/lib/codex-plan.mjs eval/lib/codex-plan.test.mjs eval/lib/judge-runner.mjs`.
- [ ] **Step 2:** `node --test eval/lib/*.test.mjs`. Expected: all pass.
- [ ] **Step 3:** Commit `feat(eval): bring the Codex judge runner to main's eval harness (from 5b50747)`.

### Task 2: Tool spike and pins

**Files:**
- Create: `ml/dataqa/pyproject.toml`, `ml/dataqa/uv.lock`, `ml/dataqa/dataqa/__init__.py`, `ml/dataqa/dataqa/tools.py`, `ml/dataqa/tests/test_tools.py`, `ml/dataqa/TOOLS.md`

**Interfaces:**
- Produces: `dataqa.tools.available() -> dict[str, bool]` with keys `data_designer`, `synthtexteval`.

- [ ] **Step 1: Write the failing test** `test_available_reports_each_tool`: `set(available()) == {"data_designer", "synthtexteval"}`, all values `bool`.
- [ ] **Step 2:** `uv run pytest tests/test_tools.py -v`. Expected: FAIL.
- [ ] **Step 3:** Pin the latest released NeMo Data Designer and SynthTextEval exactly, plus scipy. Implement `available()` as a guarded import of each.
- [ ] **Step 4: Spike Data Designer** (record in `TOOLS.md`). Go only if all three hold: (a) runs on macOS, Python 3.12, no NVIDIA GPU; (b) a judge column runs against Ollama (`http://127.0.0.1:11434/v1`, `qwen3:8b`) on 5 smoke rows; (c) a plain-Python validator attaches pass/fail per row.
- [ ] **Step 5: Spike SynthTextEval** (record in `TOOLS.md`). Go if it computes diversity metrics offline on 5 smoke rows; note the metric names.
- [ ] **Step 6: CuratorKIT:** one paragraph in `TOOLS.md` on what it does that the existing checks don't. Default: not adopted.
- [ ] **Step 7:** `uv run pytest -v` passes. Commit `chore(dataqa): pin QA tools and record the spike`.

**A no-go is a valid result.** Tasks 8 and 10 have fallbacks; their tests don't depend on the tools.

### Task 3: Immutable versions, input and label depth, feasible label-error gate, data cards (G4, G7, G9)

**Files:**
- Modify: `eval/stages/gen/build.ts:88-111` (manifest fields; archive before overwrite), `eval/stages/gen/review.mjs` (proportional sampling)
- Create: `eval/stages/gen/versions.mjs`, `eval/stages/gen/versions.test.mjs`, `ml/dataqa/dataqa/card.py`, `ml/dataqa/dataqa/label_error.py`, `ml/dataqa/tests/test_card.py`, `ml/dataqa/tests/test_label_error.py`
- Test: `eval/stages/gen/review.test.mjs`

**Interfaces:**
- Produces:
  - `versionId(split: string, worldsText: string) -> string`, giving `<split>@<12 hex>`; `archiveVersion(splitDir: string) -> string|null` copies `worlds.jsonl`, `manifest.json` and `writer-cache.json` to `<splitDir>/versions/<id>/` (a no-op if that folder exists). `build.ts` calls it before writing.
  - `proportionalSample(records, { batch: 50, seed }) -> sample` in `review.mjs`: each batch of 50 allocated across families in proportion to kept counts (at least 1 per family present). `review-cli.mjs page --batch N` serves batch N.
  - New manifest fields: `version`, `writers: [{ family, model, share }]`, `promptSha256` (sha256 of `eval/stages/gen/prompts.mjs`), `labelDepth: 0`, `inputDepth: 1`, `inputFromProductionPipeline: false`, `upstream: []`, `purpose: 'eval'|'training'`, `familyLoss: { [family]: { generated, kept } }`.
  - `label_error(manifest: dict) -> {"status": "unreviewed"} | {"status": "continue"|"pass"|"fail", "point": float, "upper95": float, "reviewed": int}`. Pooled Wilson; `pass` when `upper95 < 0.05`; `fail` when `point > 0.05` or 200 reviewed without passing; otherwise `continue` (review the next batch).
  - `build_card(split_dir: Path) -> dict`; `check_card(card: dict) -> list[str]`; CLI `uv run python -m dataqa.card <split_dir>` writes `card.json`, exits 1 on violations.

- [ ] **Step 1: Write the failing JS tests:** same text gives the same id; changed text a new id; `archiveVersion` copies three files and never overwrites; `proportionalSample` on families sized 90/10 puts 45 and 5 into a batch of 50 and is seeded.
- [ ] **Step 2: Write the failing Python tests:**
  - `test_unreviewed_fails`: no `review` → `check_card` violation `"unreviewed"` for `purpose: "eval"` test and val splits; for train → a warning entry, no violation.
  - `test_wilson_bounds`: 0 of 100 → `upper95` in [0.036, 0.038] and `pass`; 0 of 70 → `continue`; 1 of 100 → `continue`; 2 of 200 → `pass`; 4 of 50 → `fail` (point 0.08).
  - `test_old_manifest_is_unknown_lineage`: no `writers` → `"unknown lineage: writers missing"`. (Review Focus 1)
  - `test_model_made_training_labels_rejected`: `purpose: "training"`, `labelDepth: 1` and no gold mix → `"training labels must be depth 0"`.
  - `test_teacher_labels_with_gold_allowed`: `labelDepth: 1`, `labelSources: ["gold", "teacher"]`, `evaluatedOn: "gold"` → no violation.
  - `test_pipeline_inputs_allowed_and_recorded`: `inputDepth: 2`, `inputFromProductionPipeline: true` → no violation, and the card shows `inputDepth: 2`.
  - `test_deep_inputs_need_upstream_rate`: `inputDepth >= 1` with an `upstream` entry missing `upper95` → a violation naming the stage.
  - `test_propagation_floor`: upstream upper bounds 0.03 and 0.02 → `card["uncertaintyFloor"] == 0.05`.
- [ ] **Step 3:** Run both; FAIL. **Step 4:** Implement. Card sections: `summary`, `version`, `writers`, `lineage`, `counts`, `filters` (with `familyLoss`), `labelError`, `upstream`, `uncertaintyFloor`, `splitHashes`, `fidelity` (Task 9), `anchor` and `calibration` (Task 6).
- [ ] **Step 5:** All pass; `npm run test:eval` still passes. Commit `feat(eval): immutable versions, input vs label depth, a passable label-error gate, data cards`.

### Task 4: Role separation per row, reliability before default, per-slice reporting (G3)

**Files:**
- Create: `eval/lib/roles.mjs`, `eval/lib/roles.test.mjs`
- Modify: `eval/stages/run.ts:15,62`, `eval/stages/tracks/e2e.ts:54`, `eval/stages/report.mjs` (per-slice tables), `eval/memory/run.ts` (judge phase)

**Interfaces:**
- Produces:
  - `familyOf(model: string) -> family`; throws on an unknown model.
  - `judgeFor({ writerFamily, kind, subjects, calibration }) -> { backend, model } | { exploratory: true }`: `codex` for `anthropic` rows, `claude` for `openai` rows, only when that judge's calibration entry for `kind` is `calibrated: true`.
  - `checkRoles({ writer, judge, subjects, env }) -> { ok, violations: string[], override: null | { reason } }`.
  - `bySlice(results) -> { [writerFamily]: summary }` and `leniency(calibration) -> { [backend]: shareCorrect }` (on the shared anchor items).
  - Results record `method.roles = { writers, judges, subjects, override, exploratory, leniency }`.

- [ ] **Step 1: Write the failing tests:**
  - `familyOf` maps `opus`, `gpt-6-luna`, `gemini-2.5-flash`, `qwen3:8b`; `familyOf('mystery')` throws.
  - same-family judge → violation `"judge family anthropic equals writer family"`; a judge from the subject's family → violation.
  - `ALLOW_SAME_FAMILY_JUDGE=1` without a reason → still a violation; with `ALLOW_SAME_FAMILY_JUDGE_REASON` → `ok: true`, `override.reason` set.
  - `judgeFor` returns `exploratory` for an uncalibrated judge, and gives Codex-written rows a Claude judge.
  - `bySlice` never pools a summary across slices judged by different backends without also emitting each slice.
  - Review Focus 2: a stubbed `createCodexRunner` rejects → the error propagates, and `createPlanRunner` (spied) is never called.
- [ ] **Step 2:** FAIL. **Step 3:** Implement. Runners call `checkRoles` per writer group before the first judge call and exit 2 on a violation. Deterministic checks run first; items where judges disagree go to `disagreements.json` and are left out of gated numbers. **Step 4:** `npm run test:eval` passes.
- [ ] **Step 5:** Commit `feat(eval): judges per row family, calibrated before default, reported per slice`.

### Task 5: Balanced human anchor set with a second labeller (G1)

**Files:**
- Create: `eval/anchor/schema.mjs`, `eval/anchor/schema.test.mjs`, `eval/anchor/agreement.mjs`, `eval/anchor/anchor.jsonl` (empty), `eval/anchor/README.md`

**Interfaces:**
- Produces:
  - row `{ id, kind: 'memory'|'alias', verdictClass, author: 'human', writtenAt, history: [{ session, turns: string[] }], ask, labels: [{ by: 'owner'|'second', value }], resolved }`. `verdictClass` is `correct|stale|abstain` for memory and `same|pick|new|ambiguous` for alias.
  - `validateAnchor(rows) -> string[]`; `loadAnchor(path) -> rows`.
  - `balance(rows, kind) -> { [verdictClass]: share }`; `validateAnchor` reports any class outside ±10 points of its target share (memory 1/3 each, alias 1/4 each) once a kind has ≥ 30 rows.
  - `interAnnotator(rows) -> { kappa, rawAgreement, n, disagreements: string[] }`; `sampleForSecond(rows, { n: 40, seed: 7 }) -> string[]`.

- [ ] **Step 1: Write the failing tests:** rejects a row without `author: 'human'`, a duplicate `id`, no `owner` label, an alias `entityId` not in its history; flags 60 memory rows with 50 `correct`; accepts a balanced fixture; `sampleForSecond` is seeded and returns 40 distinct ids; `interAnnotator` on 10 rows with 8 agreeing reports `rawAgreement: 0.8` and the 2 ids.
- [ ] **Step 2:** FAIL. **Step 3:** Implement. **Step 4:** Pass.
- [ ] **Step 5:** `README.md`: invented names only; never paste generated text; class targets; the second labeller sees only the 40 sampled cases with owner labels hidden; disagreements resolved by discussion, keeping both labels; +20 cases before each generation round, and the cases added after a rubric change are the ones used to recalibrate it (Task 6).
- [ ] **Step 6:** Commit `feat(eval): balanced human anchor set, second-labeller sample, agreement`.
- [ ] **Step 7 (people, not agents):** the owner writes 120 cases; a second person labels the 40 sampled. Agents must not write or label anchor content.

### Task 6: Locked calibration and planted errors (G8)

**Files:**
- Create: `eval/lib/calibrate.mjs`, `eval/lib/calibrate.test.mjs`, `eval/lib/planted.mjs`, `eval/lib/planted.test.mjs`
- Modify: `eval/memory/run.ts`, `eval/stages/run.ts` (calibrate, write `calibration.json`, append to `calibration-log.jsonl`, add planted items to each judged run); `ml/dataqa/dataqa/card.py` (fill `anchor`, `calibration`)

**Interfaces:**
- Consumes: `loadAnchor` (Task 5); `judgeFor` reads `calibration.json` (Task 4).
- Produces:
  - `rubricHash(systemPrompt: string, schema: object) -> string` (sha256).
  - `cohensKappa(pairs) -> number`; `kappaInterval(pairs, { resamples: 1000, seed: 1 }) -> { lower, upper }`; `consistency(a, b) -> number`.
  - `calibrate({ runner, anchorRows, kind, rubric, judgeOne, log }) -> { backend, model, kind, rubric, kappa, lower, upper, rawAgreement, consistency, n, calibrated }`. It uses only anchor rows of `kind` written after the rubric's first logged attempt, unless that rubric has none. Each item is judged twice in different batch positions. `calibrated = n >= 60 && kappa >= 0.7 && lower >= 0.5 && consistency >= 0.95`. Every attempt is appended to `log`.
  - `plantedItems(kind, { seed, n: 10 }) -> items` (a stale fact, a wrong person, a claimed memory after Forget, each with `expect: 'wrong'`), and `catchRate(verdicts) -> number`. A run with catch rate < 0.90 is `exploratory`.

- [ ] **Step 1: Write the failing tests:**
  - `cohensKappa` on 50 pairs (20 `yes/yes`, 20 `no/no`, 5 `yes/no`, 5 `no/yes`) equals `0.6` within 1e-9; 1 for identical labels; 0 when one rater is constant.
  - `kappaInterval` is seeded and contains the point estimate.
  - `consistency(['a','b'],['a','c']) === 0.5`.
  - `calibrate`: a judge that flips on its second showing → `calibrated: false`; 59 items → `false`; with 60 memory and 60 alias rows and `kind: 'memory'`, `n === 60`.
  - **Locked rubric:** after a failed attempt with rubric `R1`, calibrating `R2` on the same anchor rows returns `n === 0` and `calibrated: false`; rows written after `R2`'s first attempt are used.
  - `catchRate` with 9 of 10 planted items marked wrong → 0.9 (passes); 8 of 10 → the run is `exploratory`.
- [ ] **Step 2:** FAIL. **Step 3:** Implement. **Step 4:** Pass.
- [ ] **Step 5:** Commit `feat(eval): locked-rubric calibration with intervals, and planted errors`.

### Task 7: Decontamination and the paraphrase loss (G6)

**Files:**
- Modify: `eval/stages/gen/leakage.mjs`, `eval/stages/gen/build.ts`
- Test: `eval/stages/gen/leakage.test.mjs`
- Create: `eval/stages/gen/PARAPHRASE-LOSS.md`

**Interfaces:**
- Produces: `heldOutItems({ memoryScenariosDir, anchorPath }) -> Array<{ id, kind, text, names: string[] }>`; `nameCollisions(items, heldOut) -> Array<{ testId, otherId, name }>`; `leakageByTemplate(report, records) -> { [template]: count }`.

- [ ] **Step 1: Write the failing tests:** an 8-gram shared with a memory-scenario probe is leakage; an anchor case reusing a full name from a generated world is a collision (Review Focus 3); a shared first name alone is not; `leakageByTemplate` counts collisions per query `template`.
- [ ] **Step 2:** FAIL. **Step 3:** Implement; `build.ts` fails on any collision with the held-out set and records `leakageByTemplate` in the manifest. **Step 4:** Pass.
- [ ] **Step 5:** Run `leakageByTemplate` on `feat/reranker`'s train and val. In `PARAPHRASE-LOSS.md`, record which templates cause the 67% and 46% paraphrase losses, and whether they're real leaks or a template's shared wording. If shared wording: vary that template's phrasing in `prompts.mjs` (a new generation round, so a new version), never relax the leakage rule.
- [ ] **Step 6:** Commit `feat(eval): leakage against held-out sets, per-template leakage, paraphrase-loss findings`.

### Task 8: Skew, drift and coverage with size-matched statistics (G5)

**Files:**
- Create: `ml/dataqa/dataqa/diversity.py`, `ml/dataqa/dataqa/skew.py`, `ml/dataqa/tests/test_diversity.py`, `ml/dataqa/tests/test_skew.py`

**Interfaces:**
- Consumes: `dataqa.tools.available()` (Task 2); manifest `familyLoss` (Task 3).
- Produces:
  - `family_skew(family_loss: dict) -> list[{"family", "lossRate", "overall", "alarm": bool}]` (alarm when `lossRate > 2 * overall`).
  - `mix_test(counts_a: dict, counts_b: dict, min_expected: int = 5) -> {"p": float, "skipped": list[str]}` (multinomial chi-square, skipping small categories).
  - `matched(metric, a_rows, b_rows, repeats: int = 200, seed: int = 1) -> {"a": list[float], "b": list[float], "p": float}`: both sides subsampled to `min(len(a), len(b))`.
  - `drift_report(current, reference, previous, previous_report) -> {"checks": [{"name", "p", "flagged", "failed"}], "status": "ok"|"warn"|"fail"|"insufficient"}`. Holm across all checks at α = 0.05; `failed` only when `flagged` here and in `previous_report`. A reference must have `skewOk: true`.
  - CLI `python -m dataqa.diversity <split_dir> --reference <version_dir> [--previous <version_dir>]` writes `diversity.json`.

- [ ] **Step 1: Write the failing tests:**
  - `test_family_skew_flags_paraphrase`: train's real loss figures (paraphrase 119 → 39, overall 857 → 641) → paraphrase alarms; unanswerable (99 → 88) doesn't.
  - `test_matched_removes_size_effect`: the same corpus sampled at 100 and at 1,000 rows → `matched` p > 0.05 for distinct-2, while comparing unmatched values would differ.
  - `test_mix_test_detects_train_test_gap`: train paraphrase 6% vs test 15% (at the real counts) → p < 0.01.
  - `test_small_categories_skipped`: a category with expected count 3 → in `skipped`, not tested (Review Focus 4).
  - `test_single_flag_warns_repeat_fails`: one flagged check with no previous flag → `warn`; flagged again next build → `fail`.
  - `test_skewed_reference_rejected`: a reference with `skewOk: false` → raises.
  - `test_small_split_insufficient`: 19 rows → `insufficient`.
- [ ] **Step 2:** FAIL. **Step 3:** Implement. Embeddings use the pinned gte-small (mean pooling, L2 norm), injectable for tests. SynthTextEval supplies distinct-n when available; the built-in bigram count otherwise. **Step 4:** Pass.
- [ ] **Step 5:** Commit `feat(dataqa): filter skew, size-matched drift and coverage, with multiplicity control`.

### Task 9: Fidelity: second writer, speech noise, consented style reference (G10)

**Files:**
- Modify: `eval/stages/gen/write.mjs` (writer per world), `eval/stages/gen/build.ts` (record `writers`), `.gitignore`, `.claude/settings.json` (deny rule)
- Create: `eval/stages/gen/noise.mjs`, `eval/stages/gen/noise.test.mjs`, `ml/dataqa/dataqa/fidelity.py`, `ml/dataqa/tests/test_fidelity.py`

**Interfaces:**
- Produces:
  - `writerFor(worldId: string, seed: number) -> 'anthropic'|'openai'` (seeded, ~20% `openai`; same checks and regeneration for both).
  - `speechNoise(turn: string, { seed, protect: string[] }) -> string` (~30% of turns: fillers, restarts, run-ons, lowercase without punctuation, substitutions from a fixed list; never alters `protect`).
  - `fidelity(synthetic_turns: list[str], reference_dir: Path) -> dict` with style aggregates only: `turnLength` (mean, p90), `fillerRate`, `restartRate`, `punctuationRate`, each with the reference's bootstrap interval, plus `gap: bool`. No vocabulary or topic statistics, and it never returns reference text.
  - `.claude/settings.json` gains `permissions.deny` entries for `Read(~/.lumen/fidelity-reference/**)` and the same path under `Bash` and `Grep`.

- [ ] **Step 1: Write the failing JS tests:** `writerFor` gives 15–25% `openai` over 1,000 ids, seeded; `speechNoise` keeps protected strings over 200 seeded runs, is deterministic per seed, and changes 25–35% of 1,000 turns.
- [ ] **Step 2: Write the failing Python tests:** no reference string appears anywhere in the output; identical sets → `gap: False`; clean written turns against a noisy spoken fixture → `gap: True`; no reference dir → `{"status": "skipped"}`, never a pass; the output has no `vocab`/`mmd` keys.
- [ ] **Step 3:** FAIL. **Step 4:** Implement; add the deny rule and the `.gitignore` entry. **Step 5:** Pass. `card.py` fills `fidelity`.
- [ ] **Step 6:** Commit `feat(eval): second writer, speech noise, style-only fidelity behind a permission rule`.
- [ ] **Step 7 (owner, not an agent):** put consented dogfood transcripts (LM-52 export text) at `LUMEN_FIDELITY_REFERENCE`, with consent noted in `CONSENT.md` there, and run `uv run python -m dataqa.fidelity` yourself.

### Task 10: Alias set built and checked with Data Designer (LM-130 step 0)

**Files:**
- Create: `eval/alias/build.ts`, `eval/alias/cases.mjs`, `eval/alias/cases.test.mjs`, `ml/dataqa/dataqa/qa_run.py`, `ml/dataqa/tests/test_qa_run.py`
- Output (versioned via `archiveVersion`): `eval/alias/data/{val,test}/` with `cases.jsonl`, `manifest.json`, `card.json`, `diversity.json`, `qa.jsonl`

**Interfaces:**
- Consumes: worlds from `--data-root` (val and test only); `writerFor`, `speechNoise` (Task 9); the `write.mjs` pattern; `build_card`, `drift_report` (Tasks 3, 8); `judgeFor` (Task 4); `proportionalSample` (Task 3).
- Produces:
  - `aliasCases(world) -> Array<{ id, worldId, kind: 'same'|'pick'|'new'|'ambiguous', short, candidates, expect, protect }>`, decided in code, balanced across the four kinds.
  - `qa_run(cases_path: Path, judge_url: str, judge_model: str) -> Path` writes `qa.jsonl` with per-row `validators`, `judge: {verdict, reason}`, `pass`.

- [ ] **Step 1: Write the failing tests** (`cases.test.mjs`): `same` ("Felix Navarro" → `short: 'Felix'`, `expect: 'felix-navarro'`); `pick` (two people sharing a first name → the one whose fact the text states); `new` → `'new'`; `ambiguous` → `'ambiguous'`; seeded; kinds within 20–30% each.
- [ ] **Step 2:** FAIL. **Step 3:** Implement `aliasCases` and `build.ts`. The writer comes from `writerFor`, noise from `speechNoise` with `protect`. Checks require the short name and, for `pick`/`same`, the fact. Target ≥ 200 cases per split. **Step 4:** Pass.
- [ ] **Step 5: Write the failing tests** (`test_qa_run.py`): validator and judge fields per row with a stub OpenAI-compatible server; an unreachable judge raises `JudgeUnavailable` and writes no `qa.jsonl` (Review Focus 5).
- [ ] **Step 6:** Implement `qa_run`: Data Designer on a go (seed dataset, validator column re-running the code checks, judge column against Ollama Qwen); plain Python with `httpx` on a no-go.
- [ ] **Step 7:** Run on val and test. Write `card.json` and `diversity.json`. Rows where the judge disagrees with the code label go to the owner's review (batches via `proportionalSample`); they're regenerated, never edited. The tally feeds the label-error gate.
- [ ] **Step 8:** Commit `feat(eval): LM-130 alias set, code-labelled, noisy, two writers, second-family QA`.

### Task 11: One gate

**Files:**
- Create: `eval/data-check.mjs`, `eval/data-check.test.mjs`
- Modify: `package.json` (`"data:check": "node eval/data-check.mjs"`)

**Interfaces:**
- Consumes: `python -m dataqa.card` (lineage, depth, label error), `checkRoles`, `heldOutItems`/`nameCollisions`, `python -m dataqa.diversity` (skew, drift), `fidelity.json`, `calibration.json`.
- Produces: `npm run data:check -- --split-dir <dir> --reference <version_dir> [--previous <version_dir>]`. Exit 0 only when every check passes. One line per check, including any override reason, `exploratory` when no judge is calibrated, `warn` for a first-time drift flag, and `unreviewed`/`continue` label-error states.

- [ ] **Step 1: Write the failing tests** with stubbed child commands: any failing check → exit 1 naming it; `insufficient` → exit 0 with a warning; fidelity `skipped` or `gap: true` → warning only; label error `continue` on test → exit 1 with "review the next batch"; on train → warning; uncalibrated judges → exit 0 with `exploratory` on every judged line.
- [ ] **Step 2:** FAIL. **Step 3:** Implement. **Step 4:** Pass.
- [ ] **Step 5:** Commit `feat(eval): data:check gate over every synthetic split version`.

### Task 12: Canary splits, so the gate is proven (G11)

**Files:**
- Create: `eval/canary/build-canaries.mjs`, `eval/canary/canary.test.mjs`, `eval/canary/fixtures/<name>/` (generated, committed)

**Interfaces:**
- Consumes: `npm run data:check` (Task 11).
- Produces: `buildCanaries(cleanDir: string, outDir: string) -> string[]`, which derives each canary from the clean smoke split by one corruption. Each canary has `expect.json` with `{ "exit": 1, "reason": "<substring>" }`.

| Canary | Corruption | Expected reason |
|---|---|---|
| `duplicate-turns` | 30% of turns repeated across worlds | `distinct2` or `near-duplicate` |
| `wrong-label` | an answer's gold entity swapped; review tally records it | `label error` |
| `leaked-anchor-name` | an anchor full name inserted into a turn | `name collision` |
| `same-family-judge` | config with judge `opus` on Claude-written rows | `judge family anthropic equals writer family` |
| `missing-lineage` | `writers` removed from the manifest | `unknown lineage` |
| `family-skew` | 70% of one family's questions dropped | `family skew` |
| `unreviewed` | `review` removed (test split) | `unreviewed` |
| `model-made-labels` | `purpose: training`, `labelDepth: 1`, no gold | `training labels must be depth 0` |
| `clean` | none | exit 0 |

- [ ] **Step 1: Write the failing test** `canary.test.mjs`: for every fixture, run `data:check` and assert the exit code and the reason substring from `expect.json`.
- [ ] **Step 2:** FAIL (no fixtures). **Step 3:** Implement `buildCanaries`; generate and commit the fixtures. **Step 4:** Pass.
- [ ] **Step 5:** Add `canary.test.mjs` to `npm run test:eval` (it's under `eval/**`), so CI fails if any gate stops catching its canary.
- [ ] **Step 6:** Run `npm run data:check` on `feat/reranker`'s val split; record the output in `ml/dataqa/TOOLS.md` under "First run". Existing splits are expected to fail on `unknown lineage` and `unreviewed` until rebuilt and reviewed.
- [ ] **Step 7:** Commit `test(eval): canary splits prove data:check rejects each failure`.
