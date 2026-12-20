# QA tool spike (Task 2)

Pins (exact, `pyproject.toml`): `data-designer==1.1.0` (NVIDIA NeMo Data Designer; the PyPI name is `data-designer`, import `data_designer`), `scipy==1.18.1`. SynthTextEval was pinned for the spike (`synthtexteval==1.1.1`) and has since been dropped from `pyproject.toml` and `uv.lock` (no-go below, ruling R6). Python 3.12, macOS arm64, no NVIDIA GPU. `uv.lock` is committed.

`dataqa.tools.available()` reports `{data_designer, synthtexteval}` from `importlib.util.find_spec`, without importing either (importing SynthTextEval fetched NLTK `punkt` data as a side effect). With the dependency dropped, `synthtexteval` is `False` unless installed by hand.

## NeMo Data Designer 1.1.0: GO

- (a) Installs and runs on macOS arm64, Python 3.12, no GPU. Pure client-side config plus engine; no local model needed.
- (b) Judge column works against Ollama (`http://127.0.0.1:11434/v1`, `provider_type="openai"`, `skip_health_check=True`). Ran `LLMJudgeColumnConfig` with one `Score` on the 3 smoke rows (3 ok, 0 failed, about 18 s on qwen2.5:1.5b). Output is `{'Fluency': {'reasoning': ..., 'score': 3}}` per row. Seeds come from `DataFrameSeedSource(df=...)` + `with_seed_dataset`; run with `DataDesigner(artifact_path=..., model_providers=[...]).preview(builder, num_records=n)`.
- (c) A plain-Python validator attaches per-row pass/fail: `ValidationColumnConfig(validator_type="local_callable", validator_params=LocalCallableValidatorParams(validation_function=fn))` where `fn(df) -> DataFrame` with a bool `is_valid` column. Result column holds `{'is_valid': True}` per row.
- Judge model: `DATAQA_JUDGE_MODEL` (default `qwen2.5:1.5b`, see `dataqa.tools.judge_model()`). The brief's `qwen3:8b` is not installed; a larger Qwen would need the owner to `ollama pull` it. A 1.5B judge gave 3/3 on every row, so it is a plumbing check, not a discriminating judge. gemma3 is deliberately not used (same family as the system under test).
- Only 3 smoke rows exist (`eval/stages/data/smoke/test/worlds.jsonl` has 3 lines, not 5); the spike used all 3.

## SynthTextEval 1.1.1: NO-GO for diversity metrics (dropped)

It installs and imports, but it has no diversity metrics. Its surface is:
- `text_quality`: `mauve`, `fid` (actually mean cosine similarity of synthetic vs. reference MiniLM embeddings), `synth perplexity`, `real perplexity`.
- `descriptive`: `TextDescriptor` (entity counts, n-gram frequency, TF-IDF, LDA topics), plus privacy, fairness, downstream modules.

Offline results on 3 smoke rows: `fid` ran (0.755) only because `all-MiniLM-L6-v2` is already in the local HF cache (otherwise about 90 MB download). `mauve` and perplexity default to `gpt2` featurizers (about 550 MB, not cached): above the 500 MB bar, so recorded as no-go rather than downloaded (MAUVE failed offline with OSError). `TextDescriptor.__init__` needs spaCy `en_core_web_sm`, which is not installed (a separate model download). None of these is distinct-n / self-similarity style diversity. Task 8 should use its plain-Python fallback (distinct-n, pairwise similarity with scipy).

## CuratorKIT: not adopted

Not installed or evaluated. By its description it targets curation and filtering of large corpora (dedup, scoring, ranking at scale) using model-based scorers, which adds heavy dependencies and models. The existing checks already cover dedup, leakage and structural validity on corpora of this size (hundreds of rows), and Data Designer validators cover per-row rules. Revisit only if corpus size or curation needs grow.

## Fidelity reference (style only, owner's command)

`uv run python -m dataqa.fidelity <split_dir>` compares synthetic turns with the owner's consented dogfood transcripts at `~/.lumen/fidelity-reference` (override: `LUMEN_FIDELITY_REFERENCE`; needs a `CONSENT.md` there). It writes `<split_dir>/fidelity.json` with style aggregates only (turn length, filler, restart and punctuation rates, each with the reference's bootstrap interval, plus `gap`); no vocabulary or topic statistics, no reference text. Without the folder the result is `{"status": "skipped"}`, which the card reports as not a pass.

Protection: `.claude/settings.json` denies `Read` and `Edit` on `~/.lumen/fidelity-reference/**` (Read rules also govern Grep and Glob). Bash cannot be path-scoped reliably, so an agent shell could still `cat` the folder; the deny rule does not close that. Run this command yourself, never from an agent session, and do not add allow rules for the folder.

## First run (Task 12)

`npm run data:check -- --split-dir <val> --reference <val>` on `feat/reranker`'s val split (extracted with `git archive feat/reranker eval/stages/data | tar -x -C <scratch>`; the split is its own reference because that version has no `familyLoss`, so no reference can pass the skew gate). Exit 1:

```
lineage: fail — unknown lineage: writers missing
depth: ok — label depth ?, input depth ?
upstream: ok — 0 upstream stage(s) with error rates
label-error: fail — unreviewed: no labels reviewed yet
roles: fail — writer family unknown: no record or manifest names a writer
qa: skipped — no second-family QA recorded
leakage: ok — clean against 73 held-out item(s)
diversity-skew: fail — diversity child exited 1 without writing diversity.json
diversity-drift: fail — diversity child exited 1 without writing diversity.json
fidelity: skipped — fidelity.json not produced (style fidelity is optional)
data:check: FAIL (lineage, label-error, roles, diversity-skew, diversity-drift)
```

As expected, the existing split fails on `unknown lineage` and `unreviewed` until rebuilt and reviewed. The diversity failures are the same cause: the old manifest has no `familyLoss`, so the reference is rejected (`reference must have skewOk: true`).

## Canary splits

`eval/canary/fixtures/<name>/` are built by `node eval/canary/build-canaries.mjs` from the smoke split (`clean` is the smoke split's 3 worlds with a stub review, judge and calibration; every other fixture is `clean` plus one corruption). `eval/canary/canary.test.mjs` (part of `npm run test:eval`) runs `data:check --calibration <fixture>/calibration.json` on each and asserts exit and reason. `duplicate-turns` fails on the deterministic `duplicates` line (more than 5% of turns exact or near-duplicate, Jaccard >= 0.8) with no previous report; the drift statistics were too weak for it (30% duplicated turns flagged in only 7 of 20 power runs). `clean` used to replicate the smoke worlds 8 times under renames, but those copies are near-duplicates of each other, so it is now the smoke split itself.

## Gate defaults

Without `--previous`, `data:check` compares with `<split>/versions/<manifest.previousVersion>` when that archived version exists. A reference that is the split itself (same dir or same `manifest.version`) makes the reference comparison vacuous, so `diversity-drift` reports `skipped` (not `ok`) unless checks against a previous version exist.
