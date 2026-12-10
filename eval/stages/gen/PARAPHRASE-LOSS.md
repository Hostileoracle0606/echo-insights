# Why the leakage filter removed paraphrase questions (G6, ruling R19)

Source: `feat/reranker`'s `eval/stages/data/{train,val,test}` (extracted with `git archive` to a scratch dir),
re-checked with `leakageReport` against the other two splits. No generation or build was run.

## Result

The paraphrase loss is **shared template wording, not real leakage.** Every `paraphrase.indirect` question is
generated from one intent ("Ask how the thing the user is working on with their <bond> is going, without naming
the project or the person"). The writer restates it near-verbatim, so questions from different worlds share an
8-word run ("that thing I've been working on with my") and differ only in the bond word (sister, brother,
neighbour ...). The worlds, people and facts are disjoint across splits; nothing about any world's content leaks.
The leakage rule is unchanged (still Jaccard >= 0.8 and shared 8-gram); the fix is in the wording.

## Numbers

Paraphrase questions generated and kept (manifest `byFamily`): train 119 -> 39 (-67%), val 13 -> 7 (-46%).
`removedLeakedQueries` per template (generated / removed by leakage):

| template | train | val |
|---|---|---|
| paraphrase.indirect | 119 / 75 (63%) | 13 / 6 (46%) |
| contradiction.current_role | 107 / 21 (20%) | 14 / 0 |
| temporal_change.current | 110 / 11 (10%) | 18 / 1 |
| temporal_change.previous | 110 / 12 (11%) | 18 / 0 |
| ambiguity.by_context | 114 / 15 (13%) | 14 / 0 |
| multi_hop.workplace_town | 100 / 15 (15%) | 14 / 0 |
| distractor.similar_place | 98 / 8 (8%) | 18 / 0 |
| unanswerable.never_said | 49 / 6 (12%) | 5 / 0 |
| unanswerable.removed | 50 / 0 | 6 / 0 |

Train: 163 removed in total, 75 (46%) from the one paraphrase template. The rest of the 67% is within-split
near-duplicate removal (about 5 of the 119). Val: 6 of its 7 leaked removals are paraphrase.

Colliding pairs re-run against the other splits (`leakageByTemplate`, one count per colliding pair):
train `paraphrase.indirect` 447 (443 shared 8-gram, 4 near-duplicate); val
`paraphrase.indirect` 129 (125 shared 8-gram, 4 near-duplicate). Every partner is another split's question,
none a conversation turn. Rerunning today finds 17 colliding val queries (7 paraphrase) against 7 in the
manifest, because the manifest was written while the other splits were being built.

The shared 8-grams, across the train paraphrase collisions (pair counts):

- "that thing i ve been working on with" 271, "thing i ve been working on with my" 271
- "how s that thing i ve been working" 94
- "that thing i ve been building with my" 60, "that thing i m working on with my" 42

Typical pair: train "How's that thing I've been building with my neighbour coming along?" vs test "I keep
meaning to check in on how that thing I've been building with my friend is coming along." Different people, same
skeleton.

## Other templates: the same cause, much smaller

Their collisions are stock fillers, not content: "I mentioned it to you at some point" (distractor.similar_place,
temporal_change.*), "what did I say he/she does for a living" (contradiction.current_role). Each is 6 to 20% of its
template's train questions, and counts under 25 pairs each. They are covered by the same prompt change.

## Change (a new generation round, so a new version)

`eval/stages/gen/prompts.mjs` (prompt hash changes, so `manifest.promptSha256` and the writer-cache keys change):

1. `QUERIES_SYSTEM` forbids stock wording and names the offending phrases, and tells the writer to refer to the
   shared project in its own words instead of "that thing I've been working on with my ...".
2. `queriesPrompt` adds a per-question `shape:` hint chosen by a hash of the question id (reproducible, no
   randomness) from `SHAPES`, which is keyed by split with disjoint pools (6 train, 5 val, 6 test), the same
   discipline as `PHRASING_SETS` in `write.mjs`: a framing used in one split never appears in another, so the hints
   cannot create new shared skeletons across splits, and each pool fits its split's style (val shapes stay short,
   test shapes stay indirect or roundabout). `write.mjs` passes `world.split`; an unknown split gets no hint.
3. Tests in `prompts.test.mjs` (pools disjoint including quoted openings, no shape equals any split style, no
   style contradictions, each prompt shows only its own split's shapes).

Not changed: the leakage thresholds, and `world.mjs` intents. If the next round still loses paraphrase questions,
the next lever is the intent text in `world.mjs` ("the thing" anchors the writer on that noun).

## Held-out sets (same task)

`heldOutItems`, `nameCollisions` and `leakageByTemplate` in `leakage.mjs`. `build.ts` now fails on any
near-duplicate or shared 8-gram with a memory-eval scenario or anchor item, or a world entity name (full, two or
more words) that matches one, and writes `heldOutLeakage`, `heldOutNameCollisions` and `leakageByTemplate` to the
manifest. A shared first name alone is not a collision. The anchor set is empty today, so only the memory scenarios
are active.
