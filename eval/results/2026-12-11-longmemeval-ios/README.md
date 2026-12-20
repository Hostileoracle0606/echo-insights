# LongMemEval slice through the iOS app's memory code (2026-12-11)

Harness: `test/eval/ios_longmemeval_test.dart` + `eval/ios/server.ts` (see `eval/ios/README.md`). Same 30 questions,
answer step and scorer as `eval/longmemeval/RESULTS.md`; every turn carries its session's real date.

| System | Updated facts correct | Updated value in context | "I don't know" correct |
|---|---|---|---|
| **iOS, v2 recall (shipped default)** | **4 / 17** | 3 | 6 / 10 |
| iOS, v3 recall | not measured (see below) | | |
| Mem0 2.2.1 | 12 / 17 | 13 | 7 / 10 |
| Graphiti 0.32.1 | 6 / 17 | 6 | 9 / 10 |

iOS saved 95 facts across the 30 questions and lost no turns, but v2 recall does not return facts, so the model answers
from entity descriptions and often gives the older value (37 vs 38 stamps, 4 vs 5 projects, 17 vs 25 postcards).

v3 is not measured: the first v3 run used a local function server without `MEMORY_QUERY_ROUTING_ENABLED=true`, so every
answer was "insufficient evidence" (discarded, kept in `ios-contexts.json` as `ios-v3` for the record); the rerun stopped
when the Gemini prepaid credits ran out (HTTP 402).

## After borrowing from Mem0/Graphiti (same day, credits topped up)

v2 recall now returns stored facts with history and dates, fact text is embedded with each entity, bare entities are
dropped. v3 rerun with routing enabled on the local function server. Files: `ios-*-after.json`.

| System | Updated facts correct (code) | Value in context | "I don't know" (code) | "I don't know" (read by hand) |
|---|---|---|---|---|
| iOS v2, before | 4 / 17 | 3 | 6 / 10 | ~8 / 10 |
| **iOS v2, after** | **8 / 17** | **10** | 3 / 10 | ~9 / 10 |
| iOS v3 | 7 / 17 (one is a wrong sum) | 9 | 4 / 10 | ~7 / 10 |
| Mem0 | 12 / 17 | 13 | 7 / 10 | |
| Graphiti | 6 / 17 | 6 | 9 / 10 | |

Remaining misses: increments stored as totals (coins +1 → 37 not 38; postcards +8 → 17 not 25), the model picking the
older of two values shown (MCU 4 vs 5, one hour vs two), and v3's calculate route summing versions of one value
(Negroni 10+5=15, MCU 17, Crash Course 15+12=27, weeks 4+3=7).

## Mem0 inside Lumen (iOS path, shadow write from the extraction Lambda)

Every newly extracted turn is also added to Mem0 (open source 3.3.1, Gemini, the project's Postgres via pgvector),
using the extractor's own forget-redacted, pseudonymized text and the turn's date; recall pseudonymizes the
question on the device and swaps names back. Files: `ios-*-mem0.json`. 30/30 questions, no lost turns.

| System | Updated facts correct (code) | Value in context | "I don't know" (code) | Read by hand |
|---|---|---|---|---|
| iOS v2 (facts + history) | 8 / 17 | 10 | 3 / 10 | ~9 / 10 KU-abst |
| **iOS + Mem0 recall** | **13 / 17** (14 by hand: "under your bed") | **14** | 7 / 10 | ~9 / 10 |
| Mem0 standalone (earlier) | 12 / 17 | 13 | 7 / 10 | |

Mem0 inside Lumen matches standalone Mem0. Its wins over v2 are values Lumen never stored as facts (followers,
baseballs, weight lost, level 100) and newest-value picks (MCU, hours, postcards). Its misses: coins (37 vs 38,
the same increment problem), a weeks count computed from a wrong absolute date, and "6 or 7 pm".

## Mem0 + event-log totals (increments stored as changes, computed when read)

Migration `20261212000000_memory_fact_increments.sql`; the memory tool joins Mem0's memories with Lumen's computed
fact values. Files: `ios-*-totals.json`. 30/30, no lost turns.

| System | Updated facts (code) | "I don't know" (code) |
|---|---|---|
| iOS + Mem0 | 13 / 17 | 7 / 10 |
| **iOS + Mem0 + totals** | 13 / 17 | **9 / 10** |

Gained: gym 6 pm, four weeks. Lost: followers (1,250 vs 1,300; extraction variance), Juan (recall call failed).
The coins case still answers 37: the extractor recorded the +1, but on a near-duplicate key
("pre-1920 American coin collection".coin_count) instead of the total's ("pre-1920 American coins".count), so the
two never join. Fact dates also show the commit time (journal entry created_at), not the replayed session date.
