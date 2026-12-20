# Ship Mem0 memory and fact increments to production

**Status** — proposed. **Branch** — `eval/longmemeval` (code and evidence). **Evidence** —
`eval/results/2026-12-11-longmemeval-ios/README.md`.

On the LongMemEval slice run through the iOS app's own memory code, recall from Mem0 answered
13 of 17 updated-fact questions, against 8 for Lumen's v2 recall and 4 before this work. Adding
the event-log totals kept 13/17 and raised correct "I don't know" answers from 7/10 to 9/10.
These tickets take that setup from the local eval to production, behind a flag, without
weakening Lumen's privacy guarantees (pseudonymized model input, forget, deletion).

## What exists today (local only)

| Piece | Where | State |
|---|---|---|
| Facts with history and dates in v2 recall; fact text in entity embeddings; bare entities dropped | `supabase/functions/retrieve-memory`, `embed-entities` | Tested, not deployed |
| Fact increments as an event log (`change` column, computed current value) | `supabase/migrations/20261218100000_memory_fact_increments.sql`, extractor prompt, `fact-answers.ts`, contract | Tested, local DB only |
| Mem0 shadow write from extraction; Mem0 search handler | `infra/lambda/extract-graph/mem0.mjs`, `core.mjs` | Tested with a fake; wired only into `eval/ios/server.ts` |
| iOS memory tool joining Mem0 + computed facts | `test/eval/ios_longmemeval_test.dart` only | Not in the app |

## Ticket order

| Ticket | Deliverable | Area | Size | Depends on |
|---|---|---|---|---|
| [MP-01](#mp-01--deploy-facts-in-recall-and-fact-increments) | Facts in recall + increments live | Supabase | S | — |
| [MP-02](#mp-02--run-mem0-in-the-extraction-lambda) | Mem0 packaged and writing in shadow | AWS / Lambda | M | — |
| [MP-03](#mp-03--mem0-recall-route) | Authenticated Mem0 search route | AWS / CDK | S | MP-02 |
| [MP-04](#mp-04--mem0-under-forget-deletion-and-export) | Mem0 rows covered by forget, delete, export | Privacy | L | MP-02 |
| [MP-05](#mp-05--ios-memory-tool-reads-mem0-and-computed-facts) | iOS memory tool joins Mem0 + facts | Flutter | M | MP-01, MP-03 |
| [MP-06](#mp-06--join-a-change-to-its-total) | Increments find their total despite name drift | Supabase / extraction | M | MP-01 |
| [MP-07](#mp-07--backfill-existing-users) | Existing journals in Mem0 | Flutter / server | M | MP-02, MP-04 |
| [MP-08](#mp-08--release-gate-and-rollout) | Eval gate, cost and latency checks, staged rollout | Eval / release | M | all |

MP-01, MP-02 and MP-06 can start in parallel. **MP-04 blocks any user-visible rollout**: no
real user's text goes into Mem0 until forget and deletion cover it.

## MP-01 — Deploy facts in recall and fact increments

**Scope.** Apply `20261218100000_memory_fact_increments.sql` to staging, then production. Deploy
`retrieve-memory` (facts section in v2 user-scope recall, increment-aware versions) and
`embed-entities` (current facts in the embedded text). Deploy the extract-graph prompt and
sanitizer change (`change: "increment"`).

**Order.** Migration first; then functions; then the Lambda. Each step is safe alone: the old
database ignores the new `change` field, and readers treat a missing `change` as `set`.

**Acceptance.**
- `supabase test db` passes on staging (fresh database), including `memory_fact_increments_test.sql`.
- After the reconcile sweep, entities with facts are re-embedded once (content hash changes); entities without facts are not.
- Recall latency (p50/p95 of `retrieve-memory` user scope) within 10% of before.

## MP-02 — Run Mem0 in the extraction Lambda

**Scope.** Package `mem0ai` (3.3.1, pinned), `pg` and `@google/genai` with the extract-graph
Lambda (CDK `NodejsFunction` bundling or a layer; today the Lambda is a plain asset with no
`node_modules`). Build the memory with `createMem0FromConfig` and pass it as `mem0` to
`createExtractGraphHandler`, behind `MEM0_ENABLED` (default off).

**Decisions to make.**
- **Storage.** Mem0's pgvector store creates its tables in `public` (`mem0_memories`, `*_entities`, `memory_migrations`), which fails the deletion-inventory test. Give it a dedicated schema and role, with no access for `anon` or `authenticated`.
- **Connection.** Supabase pooler URL in Secrets Manager; one client per warm Lambda.
- **Cost and latency.** Mem0 makes several Gemini calls per turn. It runs alongside extraction, but the handler waits for it before returning. Measure turn latency and per-turn Gemini cost on staging; check the Lambda timeout.

**Acceptance.**
- With the flag on in staging, every newly extracted turn adds one Mem0 entry: dated, keyed by the authorizer's user id, with text that has been through forget redaction and pseudonymization.
- A Mem0 failure never changes the extraction reply, and a retried turn adds nothing (`infra/test/mem0.test.mjs`).
- No Mem0 table is reachable through PostgREST.

## MP-03 — Mem0 recall route

**Scope.** API Gateway route `POST /v1/memory/search` → `createMem0SearchHandler`, behind the
same Supabase authorizer as extraction. It returns `{ context, quotes }` (the v2 reply shape).

**Acceptance.** 401 without a valid user. Results are only ever the caller's own (filtered by
user id, with a test that uses two users). p95 under the live tool's user-scope timeout.

## MP-04 — Mem0 under forget, deletion and export

**Scope.** Every path that removes or exports a user's memory covers Mem0:
- **Account deletion:** `forgetUser` (Mem0 `deleteAll`) runs in the deletion queue, and its tables are added to the deletion inventory.
- **Delete a notebook or entry:** store `notebookId` and `entryId` in each memory's metadata at write time, and delete by them.
- **Forget a person (LM-63):** Mem0 rewrites memories in free text, so a forgotten name can live inside other sentences. Choose between deleting every memory that mentions the person's stand-in name and re-adding the redacted source turns, or dropping and rebuilding that user's Mem0 store from their (redacted) entries.
- **Export:** include Mem0 memories in the privacy export.

**Acceptance.** Deletion-guard, account-deletion and forget tests cover Mem0. After forgetting
a person, no Mem0 memory contains their name or stand-in.

### Implementation notes

**Helpers (done).** `mem0.mjs` writes `notebookId` and `entryId` (alias `turnId`) into each memory's
metadata and adds `deleteNotebook`, `deleteEntry`, `forgetPerson`, `exportUser` beside `forgetUser`
(`infra/test/mem0-privacy.test.mjs`). They list with `getAll` (no paging in mem0ai 3.3.1, so the scan
doubles `topK` until a page is not full, with `showExpired: true` so expired memories are erased too) and
delete with `delete(id)`. `forgetPerson` is a case-insensitive substring match on the memory text; callers
pass each name and stand-in the person is known by. Memories written before the tag existed carry no
`notebookId`: only `forgetUser` or a rebuild removes them.

**Who calls what.** Mem0 is reachable only from the Lambda (Gemini key, pooler URL), and the deletion
paths run in Postgres or in the app. A request to the edge function cannot be the hook:
`delete-account` only queues, and the database worker deletes the user five minutes later, so a Mem0
erase there would run before the account is gone, and a retry or a cancelled deletion would leave the two
out of step. No change was made to `delete-account`.

| Event | Where it starts | Mem0 call |
|---|---|---|
| Account deletion | `process_account_deletions()` (worker) deletes `auth.users` | `forgetUser` |
| Delete notebook / entry | app RPC (`delete_empty_notebook` and the notebook delete path) | `deleteNotebook` / `deleteEntry` |
| Forget a person | app RPC `forget_entity` | `forgetPerson` per name and stand-in the RPC redacted |
| Export | `export_my_data` | `exportUser` |

Decision: a durable queue, drained by the Lambda, not a call from the device.
1. A new table `public.mem0_erasures` (migration `20261218100100_mem0_privacy.sql`, not written yet) with
   `id`, `kind` (`user` | `notebook` | `entry` | `person`), `user_id`, `notebook_id`, `entry_id`, `names text[]`,
   `created_at`, `attempts`, `done_at`. The RPCs above and the `on_auth_user_deleted` trigger insert a row in
   the same transaction as the change, so a request is never lost and never exists without its cause.
   `names` holds stand-ins only, never real names (the DB sees pseudonymized text; confirm for
   `forget_entity`, which knows the real name).
2. `POST /v1/memory/erase` (service secret, not the user authorizer) on the extraction Lambda drains the
   queue: reads open rows, runs the helper, sets `done_at`. A pg_cron job calls it every minute through
   `pg_net`, as `process-account-deletions` does. Retries are safe: every helper is idempotent. A row older
   than 15 minutes with `done_at` null is an alert.
3. Gating: with `MEM0_ENABLED` off, rows are still queued (a later enablement must not resurrect them) and
   the drain marks them done only when Mem0 has no store configured **and** the flag has never been on in
   that environment; otherwise it leaves them open. Simplest safe rule: never mark done without a helper
   run.

**Account deletion ordering.** The trigger enqueues a `user` row, and the queue row must outlive the user.
It has no foreign key to `auth.users`. It holds only the user id, so after `done_at` is set a purge (cron,
daily) deletes finished rows. This is the one place a user id outlives the account, for at most the drain
interval plus the purge delay; state it in the privacy text.

**Deletion inventory.** Two entries, in `deletion_guard_test.sql`:
- `public.mem0_erasures`: not deleted with the user by cascade (that is the point), so the guard needs an
  explicit exemption with the reason, and a second assertion that finished rows are purged.
- Mem0's own tables (`mem0.memories`, its entity store, `memory_migrations`) once MP-02 puts them in a
  dedicated schema: not in `public`, so the `public` guard does not see them. Add a separate pgTAP check
  that lists the `mem0` schema's tables and their user-id column, so a new Mem0 table without erasure
  coverage fails. Mem0's entity store holds extracted names (a forgotten person may remain there after the
  memory rows are gone); `forgetPerson` must be followed by an entity-store sweep on the same schema, or
  `forgetUser` used. Verify against a real store before launch (open question).

**Export.** `export_my_data` is SQL and cannot call Mem0. Add `GET /v1/memory/export` (user authorizer) on
the Lambda returning `exportUser`; the app merges it into the export file. It returns the pseudonymized
memory text, so the app rehydrates names the way recall does. If the call fails the export says Mem0
memories were not included rather than silently omitting them.

**Acceptance additions.**
- Fake-Mem0 tests (done) plus a drain test: each queue kind calls the right helper, a failure leaves the
  row open, a retry finishes it.
- pgTAP: deleting a user, notebook, or forgetting a person inserts the matching `mem0_erasures` row.
- Staging check with real Mem0: after `forgetPerson`, neither `memory.search` nor the entity store returns
  the name or stand-in.

**Open questions.**
- Does the Lambda hold the real name when it runs `forgetPerson`, or only the stand-in? The memories hold
  stand-ins, so the stand-in is enough, but a name the person was known by before being pseudonymized
  (memories written before LM-63 redaction) is not covered.
- Can `pg_net` reach the Lambda URL from Supabase, or is a small EventBridge schedule polling the queue
  with the service role simpler? The second needs no inbound secret in the database.
- Mem0's entity store: confirm it is cleaned by `delete(id)` (the code path `_removeMemoryFromEntityStore`
  suggests so) with a test against pgvector.

## MP-05 — iOS memory tool reads Mem0 and computed facts

**Scope.** In `JournalNotifier`'s memory tool, behind a remote flag:
1. Pseudonymize the question (`PseudonymService.dehydrate`).
2. Call `/v1/memory/search` and `retrieve-memory` (user scope) in parallel.
3. Restore real names in Mem0's reply (`rehydrateModelOutput`).
4. Return Mem0's memories followed by the `## Facts` section. On a timeout or error, return the other part alone.

Show a change with no stated total as a change, not a total (`WorkingFact` / `context_materialiser`).

**Acceptance.** Same tool reply as the eval harness for the same inputs (unit test). Recall
p95 within the existing user-scope timeout. Flag off gives today's behaviour.

## MP-06 — Join a change to its total

**Problem.** In the eval, "+1 coin" was stored as `pre-1920 American coin collection.coin_count`
while the total was `pre-1920 American coins.count`, so the computed value stayed 37.

**Scope.** In `record_memory_facts`, when an increment arrives for a key with no total, attach
it to the user's closest existing key when the match is unambiguous: the same attribute stem
(`count`) and an entity whose name or embedding is close. If it's ambiguous, keep it as a
standalone change. Longer term, port LM-130 (earlier-session entities in extraction context)
to iOS so near-duplicate entities aren't created in the first place.

**Acceptance.** The coins case answers 38. No increment is ever attached across different
units or to an unrelated entity (database tests for the ambiguous cases).

**Implementation notes.** `20261218100200_increment_key_match.sql`: `record_memory_facts` asks
`_increment_join_target` where an increment belongs when its own key has no confirmed total. A
candidate is the same user's live confirmed numeric `set` key whose attribute ends in the same word
(`count` ~ `coin count`, plural `s` ignored), whose unit is equal ignoring case or missing on either
side, and whose entity (id plus name, generic words like collection/total/count dropped, plurals
folded) has all its words inside the other's or the reverse. Exactly one candidate key joins; none or
several keep the increment on its own key. The original key is kept in the new `memory_facts.joined_from`
column and `joinedFrom` is returned in the `recorded` item. Word-based, because pg_trgm is not installed.
`get_current_facts` is redefined only to list the new column last. Tests:
`supabase/tests/database/increment_key_match_test.sql` (coins = 38, retry, ambiguous, units, exact key wins).
Not done: fuzzier name drift (synonyms, embeddings) still stays a standalone change.

## MP-07 — Backfill existing users

**Scope.** Existing journals have no Mem0 memories. Pseudonymization happens on the device, so
the backfill runs from the app: on first launch with the flag on, send the user's stored
entries (pseudonymized and redacted, oldest first, with their dates) to a backfill endpoint.
Rate-limit the uploads and make them resumable.

**Acceptance.** After the backfill, Mem0 recall answers from older sessions. Each entry is
added at most once, the backfill can be cancelled, and forgotten people are never sent.

## MP-08 — Release gate and rollout

**Scope.**
- Run the iOS LongMemEval harness on staging 3 times per configuration: v2, Mem0, Mem0 + totals. Report mean and spread.
- Fix the scorer's known misses: "your" vs "my", reworded refusals.
- Track Gemini cost per turn, extraction and recall latency, and Mem0 errors.
- Roll out to internal users, then 10%, then everyone.

**Gate.**
- Mem0 + totals at least 12/17 updated facts and at least 8/10 abstentions (hand-checked), in every run.
- No privacy test regressions.
- p95 turn latency increase under 500 ms.
- Cost increase within budget.

**Rollback.** Turn off `MEM0_ENABLED` and the iOS flag. The graph and facts are unchanged, so
v2 recall takes over immediately.

### Entry deletion → Mem0 (decided 2026-12-12: link entries to turns)
`journal_entries.turn_id` (migration 20261218100300) is set by the commit from `entry.turnId`, which the app now sends. Deleting an entry queues an `entry` erasure targeting its turn id, which matches the `entryId` tag Mem0 memories carry. Entries committed before this column existed have no turn id; their erasure targets the entry id and finds nothing, so their Mem0 memories go only on a notebook delete, account deletion or rebuild. Tests: `supabase/tests/database/journal_entry_turn_id_test.sql`.

### Mem0 schema and role (MP-02, 2026-12-19)
Migration 20261219000000 creates the `mem0` schema and a `mem0_app` role (no login yet) whose search path starts with `mem0`, so mem0ai's unqualified tables land there, not in `public`. The role can't read Lumen's tables, and the API roles can't reach `mem0`. When the owner sets the `mem0-db-connection` secret: `alter role mem0_app with login password '…'` and use that user in the connection string. Tests: `supabase/tests/database/mem0_schema_role_test.sql`.

### Mem0 under MVP conversation encryption (merge of main #63, 2026-12-19)
The Mem0 migrations were renumbered to follow main's latest (`20261218000200`): `20261218100000`..`20261218100300`, then `20261219000000`. `20261219100000_mem0_under_encryption.sql` adapts them to sealed conversations:
- A sealed turn (`applyTurnSealed`) keeps `entry.turnId` on its ciphertext entry (wrapper around `_commit_apply_turn_sealed`; the body from main runs unchanged), so an entry delete still reaches that turn's Mem0 memories. The sealed path's placeholder entry no longer queues an erasure.
- Every forget queues the `person` erasure, including a repeat (the phone's unfinished-Forget re-run), since a turn may have reached Mem0 in between.
- `mem0_recall_blocked()`: `/v1/memory/search` answers nothing while a `person` or `user` erasure is open, and runs every line through `redact_suppressed_text` (removed and forgotten), fail-closed. The Mem0 routes call only `redact_forgotten_text`, `redact_suppressed_text` and `mem0_recall_blocked`, as the user (`mem0-redact.mjs`). The extraction handler still makes no database call; Mem0 writes go through the `mem0_app` role.
- The phone opens sealed turns itself for a rebuild (`rebuildEntryFromRow`), and screens Mem0's lines after names are restored: forgotten names redacted, a line naming a removed or blocked id dropped (`screenMem0Memories`).
- Review fixes (2026-12-20): Remove erases and rebuilds like Forget (`20261219200000`); recall and backfill wait for every open erasure; failed erasures back off 6 h and alarm (`20261219300000`); search and export use the read-only `mem0_ro` role and secret (`20261219400000`); `GET /v1/memory/export` feeds the export file; increments retry by event time (`20261219500000`). See `docs/mvp-known-limitations.md` ("Mem0").
