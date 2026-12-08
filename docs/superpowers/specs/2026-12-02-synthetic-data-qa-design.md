# Synthetic data quality assurance

Date: 2026-12-02 · Revised: 2026-12-04 (anchor power, judge reliability, fidelity, drift reference, enforced lineage); 2026-12-07 (filter skew, feasible label-error gate, input vs label depth, size-matched drift statistics, testing the checkers) · Status: proposed

## Why

Lumen's evaluation and training data is synthetic. Ways it can turn into an echo chamber:

1. **One family plays every role.** `eval/stages` worlds are written by Claude Opus (`write.mjs`), and the stage and memory evals are judged by Claude. A judge rates text from its own family as more familiar and more believable ([Wataoka et al.](https://arxiv.org/abs/2410.21819)), and hiding which model wrote it barely helps ([2611.18616](https://arxiv.org/pdf/2611.18616)).
2. **Errors compound down the pipeline.** Gemini extraction builds graphs, the reranker trains on candidate pools from those graphs, and an LLM judges answers built on top.
3. **Loops without fresh real data collapse.** Replacing data with model output each round collapses ([Gerstgrasser et al.](https://arxiv.org/abs/2404.01413)); a fixed real set only delays it ([MAD, ICLR 2024](https://arxiv.org/abs/2307.01850)).
4. **The judges we have are unreliable, whatever their family.** The Codex judge gave identical answers different grades, accepted an occupation the user had corrected, and passed a non-abstention (`ml/eval-comparison/RESULTS.md`).
5. **Synthetic text may not look like real use.** Every turn is clean written English from one writer.
6. **Quality filters already skew the data.** On `feat/reranker`, the leakage filter (`removedLeakedQueries`) trims train and val but never test. Paraphrase questions lost 67% in train (119 → 39) and 46% in val (13 → 7), and none in test. So paraphrase is about 6% of train but about 15% of test. Contradiction lost 28% in train. The model learns one mix and is graded on another.

## Already in place (keep)

- Labels decided in code, with Claude writing only the language (`eval/stages/gen/world.mjs`, `write.mjs`).
- Checks that regenerate failing text or drop the world (`write.mjs`). Within-split dedup and cross-split leakage checks (Jaccard ≥ 0.8, shared 8-grams; `leakage.mjs`).
- Owner review page (`review.mjs`), tally recorded in the manifest as `review.perFamily`. No split has a recorded review yet.
- Split manifests with writer, generator commit, counts, dropped worlds, removed duplicate and leaked queries.

## Safeguards (G1–G11)

| | Safeguard | Rule |
|---|---|---|
| G1 | Human anchor set, sized and balanced | **120 cases** written by people (60 memory probes, 60 alias cases), never generated, never trained on. **Verdict classes balanced by design** (memory: about a third each answerable-correct, wrong-if-stale, should-abstain; alias: a quarter each `same`, `pick`, `new`, `ambiguous`) so kappa isn't depressed by one dominant class. The owner writes them; a second person independently labels a random 40, and inter-annotator kappa and raw agreement are reported. Disagreements are resolved by discussion, keeping both labels. Every eval reports anchor results separately. Before each new generation round, 20 new human cases are added. |
| G2 | Labels by construction | Unchanged: labels come from code; an LLM only writes language. |
| G3 | Role separation, reliability before default | Per row, the judge family differs from the writer family and from the system under test. Writers: Anthropic (Claude, 80% of worlds) and OpenAI (Codex, 20%; G10). Subject: Google (Gemini) and the gte/reranker stack. Judges: Codex for Claude-written rows, Claude for Codex-written rows, Qwen via Ollama as a second opinion. Deterministic checks come first; a judge only rules on what code can't. A judge becomes a default only after passing G8. If none passes, judged numbers are `exploratory` and gate nothing. When judges disagree, a person decides. **Judged results are reported per writer slice**, and each judge's leniency (share of `correct` verdicts on the same anchor items) is reported, so the two slices are never compared through different judges unadjusted. The override (`ALLOW_SAME_FAMILY_JUDGE=1`) requires `ALLOW_SAME_FAMILY_JUDGE_REASON`, printed in every report the run touches. |
| G4 | Accumulate, never replace; input vs label depth | Every dataset version is immutable and content-addressed (`<split>@<first 12 hex of sha256(worlds.jsonl)>`); a rebuild writes a new version and old ones stay readable. Every row carries **`labelDepth`** and **`inputDepth`** separately: 0 = decided in code or by a person, +1 per model hop. **Training labels must be depth 0** (code or people). **Inputs may be any depth when produced by the production pipeline itself** (for example reranker pools built by Gemini extraction from Claude-written text), and the depth is recorded. **Teacher labels** (distillation) are allowed only mixed with depth-0 gold labels, and the model is evaluated on gold labels only. |
| G5 | Drift and filter skew, with size-matched statistics | Three comparisons per build: **kept vs generated** per question family (a family losing more than twice the split's overall loss rate alarms, and that version is blocked until the family is restored, by varying the template that leaks (G6) or generating more worlds, never by accepting the loss); **train vs test family mix** (a multinomial test); and **current vs a fixed reference and the previous build**. The reference is a version that passed the skew check; a skewed version can't become a reference. Scalar metrics (distinct-2, mean pairwise cosine on pinned gte-small) are computed on **equal-size random subsamples** (n = the smaller of the two, 200 repeats) because they depend on size (distinct-2 on train turns: 0.66 at 100, 0.50 at 300, 0.33 at 1,000). Coverage categories are tested on counts with a multinomial test, skipping categories with expected count under 5. **Multiplicity:** Holm correction across all checks in a build at family-wise α = 0.05; an alarm fails the build only when the same check also flagged the previous build, otherwise it warns. Splits under 20 rows report `insufficient`. |
| G6 | Decontamination | `leakage.mjs` also checks against `eval/memory/scenarios` and the anchor set (names and text). The paraphrase family's loss to the leakage filter is investigated: whether its questions truly leak, or share a template's wording, in which case the template is varied rather than the questions dropped. The consented reference (G10c) is never read by leakage checks or any agent. |
| G7 | Label error, feasible and enforced | Label error is estimated from the owner-review tally. **A split version with no review fails as `unreviewed`.** The review sample is drawn **in proportion to family size**, reviewed in batches of 50 with early stopping (stop when the pooled Wilson 95% upper bound is below 5%, or the point estimate is above 5%), up to 200 items. That bound is reachable: about 100 reviews with no errors gives 3.7%; 200 tolerates 2–3 errors. **Test and val gate on the upper bound < 5%; train reports its estimate without blocking.** Propagation: any accuracy on a downstream dataset is printed with the sum of its upstream error upper bounds as a stated floor on its uncertainty, and a dataset with `inputDepth` ≥ 1 and no upstream rates fails. |
| G8 | Judge calibration, locked and supplemented | A judge's rubric is **hashed and locked before calibration runs**; every calibration attempt is logged with that hash. A revised rubric is calibrated only on anchor cases added after the revision. Calibrated per task on that kind's anchor cases (n ≥ 60): Cohen's kappa point ≥ 0.7 and bootstrap 95% lower bound ≥ 0.5, raw agreement reported beside it, and ≥ 95% identical verdicts when the same answer is shown twice in different batch positions. **Planted errors:** each judged run includes seeded known-wrong answers (a stale fact, a wrong person, a claimed memory after Forget); the judge must catch ≥ 90% of them or the run is `exploratory`. |
| G9 | Data cards | A `card.json` beside each `manifest.json`: version id, writer families and models with shares, prompt hash, generator commit, seed range, `labelDepth` and `inputDepth`, filters with per-family loss, label-error estimate, upstream error rates, fidelity results, split hashes, anchor and calibration results with rubric hashes. |
| G10 | Fidelity to real use | (a) **Second writer:** 20% of worlds written by Codex. (b) **Speech noise:** a deterministic, seeded augmentation on 30% of turns: fillers, restarts, run-ons, missing punctuation and common transcription substitutions, with names and labelled facts kept intact. (c) **Consented reference:** the owner's own dogfood sessions, with explicit written consent, outside the repo, never trained on, never sent to a model. Because it's one speaker, only **style** statistics are compared (turn length, filler rate, restart rate, punctuation rate), not vocabulary or topic. A gap outside the reference's own bootstrap interval is reported as a warning in this version. The folder is protected by a **Claude Code permission rule denying reads of that path**, not just an instruction. |
| G11 | Testing the checkers | **Canary splits:** committed, deliberately corrupted fixtures, one per failure: duplicated turns, a wrong label, a leaked anchor name, a same-family judge, missing lineage, a family-skewing filter, an unreviewed split, a model-made training label. CI fails unless `data:check` rejects each with the expected reason, and accepts one clean fixture. |

## Tools and their role

| Tool | Role | Condition |
|---|---|---|
| [NeMo Data Designer](https://docs.nvidia.com/nemo/datadesigner/latest/dev-notes/design-principles.md) | QA layer for new datasets, starting with the LM-130 alias set: rule validators and an LLM judge column (Qwen via Ollama) over rows read from JSONL, with pass/fail on every row. | Spike passes: runs on macOS with Python 3.12 and no NVIDIA GPU, accepts a custom OpenAI-compatible endpoint, runs plain-Python validators. Fallback: the same checks in `ml/dataqa`. |
| [SynthTextEval](https://arxiv.org/pdf/2507.07229) | Diversity metrics for G5, computed on size-matched subsamples. | Spike passes: installs pinned and computes its metrics offline. Fallback: our own distinct-n and embedding dispersion. |
| [SynEval](https://arxiv.org/html/2404.14445v1) | Not used: built for tabular data. | — |
| [CuratorKIT](https://arxiv.org/pdf/2606.21631) | Assessed in the spike only. Adopted only for something the existing checks don't do. | — |
| [Data Cards](https://arxiv.org/pdf/2204.01075) / [Datasheets](https://arxiv.org/abs/1803.09010) / [Data Provenance Initiative](https://arxiv.org/pdf/2310.16787) | Field list for `card.json`. | — |
| NeMo Curator | Not used: built for web-scale corpora; our sets are hundreds to low thousands of rows. | Revisit above ~100k rows. |

## Constraints

- Claude runs through Claude Code headless on the owner's plan (`eval/lib/claude-plan.mjs`), never the API. Codex runs on the owner's plan through `eval/lib/codex-plan.mjs` (on `feat/reranker`, commit `5b50747`).
- Gemini on the paid key, under a $5 cap per plan. Local Supabase only.
- No user data in any dataset. The consented reference is the only real text; it never leaves the owner's machine and only aggregate style numbers are recorded.
- The second labeller sees only anchor cases, which contain invented names.
- Pin every tool to an exact version.
- Human workload per generation round: 20 new anchor cases, up to 200 label reviews per gated split version (test, val), and the disagreement queue.

## Out of scope

Training any model; changing production code; buying data or annotation services; transcription-error simulation that alters names.
