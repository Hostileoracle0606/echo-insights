# Anchor set

120 cases that every judge is calibrated against (Task 6) and that the leakage checks protect (Task 7).

## How rows get here (decided by the owner, 2026-12-10)

1. **Drafted.** `node eval/anchor/confirm-cli.mjs draft` builds worlds from an anchor-only name pool. Code decides every answer; Gemini (`gemini-2.5-flash`, never a judge) writes the sentences. About 10% of the proposed answers are deliberately wrong (planted); which ones is kept in `drafts/key.json` (git-ignored, don't open it before recording).
2. **Confirmed by the owner.** Open each `drafts/confirm-batchN.html`, answer yes (the proposed answer is right) or no, and download the verdicts.
3. **Recorded.** `node eval/anchor/confirm-cli.mjs record --batch N --verdicts <file>` refuses the batch unless you rejected at least 90% of its planted answers. Confirmed rows (never planted ones, never ones you said no to) are appended with `author: "owner-confirmed"` and their `draft` provenance.

## Rules

- Invented names only. Never use a real person, company or private detail.
- A freehand row, written entirely by a person, says `author: "human"`. Never paste model output into one.
- Agents must not write freehand rows or confirm drafts on the owner's behalf.

## Row format (one JSON object per line)

`{ id, kind, verdictClass, author: "human"|"owner-confirmed", draft?: { labels: "code", text: "<model>" }, writtenAt, history: [{ session, turns: string[] }], ask, labels: [{ by: "owner"|"second", verdictClass, value }], resolved: { verdictClass, value } }`

Each label asserts a verdict class. Agreement and kappa are computed on those classes (value-level agreement is reported separately). `resolved` is the final label Task 6 calibrates against: with no second label, or agreeing labels, it carries the owner's class; on disagreement it carries the class agreed in discussion.

- `kind: "memory"`: `value` has the memory probe shape from `eval/memory/scenarios/*.json`: `expect_retrieved`, and optionally `expect_not_retrieved`, `stale_text`, `expect_status`, `expect_ambiguity`.
- Every memory row, whatever its class (`correct`, `stale`, `abstain`), needs `stale_text` or a distractor (an `expect_not_retrieved` name). The memory judge only rules on stale facts, so a row with neither cannot test it and is skipped for memory-judge calibration (it still counts for the stage judge).
- `kind: "alias"`: the row also carries `entities: [{ id, name }]`, the people the history introduces. `value` is `{ entityId }` and must name one of those ids (it may be null for `new` and `ambiguous`).
- `writtenAt` is the full ISO timestamp the row was written, with time and zone (`2026-12-01T10:00:00Z`). A date alone, a loose date string or a time in the future is rejected when the file is loaded: the calibration lock compares it with attempt times.
- Every row has an `owner` label. Rows in the second-labeller sample also get a `second` label.

## Class targets

| kind | classes | target share |
| --- | --- | --- |
| memory | correct, stale, abstain | 1/3 each |
| alias | same, pick, new, ambiguous | 1/4 each |

Once a kind has 30 or more rows, `validateAnchor` reports any class more than 10 points from its target. Run `validateAnchor(loadAnchor('eval/anchor/anchor.jsonl'))` and fix every message before using the set.

## Second labeller

`sampleForSecond(rows, { n: 40, seed: 7 })` picks the 40 cases, spread across kinds and classes. The second labeller sees only those 40 cases, with the owner labels hidden. They add a `second` label to each.

`interAnnotator(rows)` reports kappa, raw agreement and the ids that disagree. Disagreements are resolved by discussion. Both labels are kept in `labels`, and `resolved` records the outcome.

## Growth and recalibration

Add 20 cases before each generation round. The cases added after a rubric change are the ones used to recalibrate that rubric (Task 6). The lock is per judge kind across backends: once any backend has tried a rubric for a kind, a different rubric for that kind (on any backend) only sees rows written after that attempt and never a row an earlier attempt saw (each attempt logs its row ids). The rubric hash covers the judge's prompt, schema, input builder, verdict mapping, the candidate builder and the version constants, so changing any judge-side code counts as a new rubric.
