# LongMemEval slice: Lumen vs Graphiti vs Mem0

Date: 2026-12-10. Data: [LongMemEval](https://huggingface.co/datasets/xiaowu0162/longmemeval-cleaned) oracle file (MIT). 30 questions: the 20 knowledge-update questions and the 10 abstention questions with the shortest histories (histories hold only the answer-bearing sessions, no distractors).

## Results

| System | Updated facts correct | Updated value reached the context | "I don't know" correct (code) |
|---|---|---|---|
| Lumen (main + per-session notebooks) | 2 / 17 | 2 | 6 / 10 |
| Lumen + PR #56 + LM-130 (cross-session extraction) | 3 / 17 | 0 | 4 / 10 |
| **Mem0** 2.2.1 | **12 / 17** | **13** | 7 / 10 |
| Graphiti 0.32.1 | 6 / 17 | 6 | **9 / 10** |

3 of the 20 knowledge-update questions have long gold answers that code can't match; they're flagged for review and left out of every row.

## Same everything except the memory design

- **Model:** `gemini-2.5-flash` for every system's extraction, `gemini-embedding-001` for Mem0 and Graphiti vectors (Lumen uses its own gte-small search).
- **Input:** the user's own lines, one session at a time; assistant replies dropped (Lumen is a journal).
- **Answer:** the same step for every system (`answer.ts`): Gemini with Lumen's production Live prompt calls the memory tool and gets that system's search text back.
- **Scoring:** the same code scorer (`slice.mjs`): the gold value in the answer, or an abstention phrase for "I don't know" questions.

## Differences to keep in mind

- **Dates:** Mem0 and Graphiti were given each session's date; Lumen's replay saves everything as "today". Dates help Graphiti most (its facts carry valid-from/until times).
- **Lumen's facts aren't in this test path:** Lumen's extractor returns structured facts (e.g. `postcards.count = 25`), but only the iOS app records them, and live recall doesn't read them. Mem0 stores exactly this kind of fact text, which is the main reason for its lead.
- **Small, noisy sample:** 17 scored update questions; one extraction run per system. The abstention matcher misses some correct refusals ("I don't seem to have a record") and the update matcher misses ordinals ("fifth" for 5), affecting all systems.
- **Public data:** the models may have seen LongMemEval.

## What it says about Lumen

The gap is in storing and returning values, not in finding the right entity. Lumen's own trace shows the extractor captures the right values, then the web/replay path drops them and live recall can't return them. Mem0's lead (12 vs 3) is what a working fact path is worth. Graphiti's lead on "I don't know" (9/10) comes from facts with time windows that make "never said" clear.

**Next for Lumen:** record facts on every client, return current facts in live recall, add an increment operation, keep a fixed attribute vocabulary, and give facts valid-from/until times (as Graphiti does).

## Reproduce

```bash
# Lumen (local Supabase, functions served, GEMINI_API_KEY)
npx vite-node --config eval/memory/vite.config.ts eval/longmemeval/run.ts -- --data longmemeval_oracle.json
# Mem0 and Graphiti (Graphiti needs Neo4j on 127.0.0.1:17687)
cd ml/memory-compare && MEM0_TELEMETRY=False GRAPHITI_TELEMETRY_ENABLED=false uv run python compare.py --data longmemeval_oracle.json --out contexts.json
npx vite-node --config eval/memory/vite.config.ts eval/longmemeval/answer-contexts.ts -- --data longmemeval_oracle.json --contexts contexts.json --out compare-answers.json
```

Results: `eval/results/2026-12-10-longmemeval-baseline/`, `eval/results/2026-12-10-longmemeval/`, `eval/results/2026-12-10-longmemeval-compare/`.
