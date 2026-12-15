# LM-94 results: extraction and graph merge on the device

**Date:** 2026-12-14 · **Branch:** `phase3/lm-94-extraction-merge` (from `phase3/base`) · **Ticket:** LM-94 in `docs/phase3-device-keys-tickets.md`.

(This file is built up commit by commit. Sections are added as the work lands.)

## Step 1: merge time (measured on this Mac, NOT an iPhone)

Tool: `tool/merge_benchmark.dart`, run with `flutter test tool/merge_benchmark.dart`. Host: Apple Silicon Mac, Dart JIT inside `flutter test`. **This is not an iPhone number and I cannot extrapolate one**: the oldest supported iPhone (iOS 16 target, A11 class) is far slower than this Mac and runs AOT code.

Data: synthetic. Counts only, invented names. No real notebook, no database, no production system was read. I did **not** look up the real largest notebook (that needs production access, which this task forbids), so the shapes are the counts the LM-90 benchmark assumed (200 entities, 300 relations, bounded by the schema's caps) and a 10x stress shape.

Baseline: today's `merge()` (the Dart half of the merge that already ran on the phone; the SQL half did not run on the phone and is not in this number). One turn of 8 entities (4 known, 4 new) and 8 relations merged into the notebook, 20 warm-up runs, 25 timed runs.

| Notebook | Median | Min | Max |
|---|---|---|---|
| 200 entities, 300 relations | 164 us | 126 us | 506 us |
| 2,000 entities, 3,000 relations | 388 us | 369 us | 634 us |

The numbers for the new merge (which also runs the SQL rules) are added below once it exists.
