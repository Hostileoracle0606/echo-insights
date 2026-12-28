# MVP known limitations and concerns

**Date:** 2026-12-18 · **Scope:** iOS app only (web app out of scope for the MVP)

This is the list of known limits, open risks and deferred work for the MVP branches. Each item names where it lives so it can be picked up later. Items marked **(release risk)** should be checked before TestFlight goes to beta users.

## Branches covered

| Branch | Commits | Base | What it does |
|---|---|---|---|
| `mvp/ci-green` | `d67e752` | `origin/main` | Fixes the two date-dependent `flutter test` failures |
| `mvp/brief-forget` | `c3b399d`..`0d2833c` | `origin/main` | Removed and forgotten names never reach the session brief |
| `mvp/ios-cross-session` | `058391f`, `bd6fafa`, `1dffc78` | `317fb5f` (PR #56) | LM-130 on iOS: extraction and retrieval see earlier sessions |
| `mvp/conversation-encryption` | `e4962d2`..`cf349b9` (23 commits) | `phase3/base` | Conversations encrypted on the phone; memory graph readable on the server |
| `mvp/mem0-merge` | PR #58 + main (#63) | `eval/longmemeval` | Mem0 notes + typed facts + running totals (13/17 on the LongMemEval slice); see "Mem0" below |

All are pushed with PRs #59–#62, merged together in #63 (`mvp/integration`). Nothing is deployed.

## Deploy order (release risk)

1. **Migration timestamps collide.** `mvp/brief-forget` adds `20261218000000_brief_redacts_removed.sql` and `mvp/conversation-encryption` adds `20261218000000_mvp_memory_readable.sql`. Supabase keys migrations by the number, so one must be renamed before merging (the encryption one moves after `20261218000100`).
2. **Brief migrations before the brief Lambda.** The Lambda calls `redact_suppressed_text`. Without the migration every brief fails with 503. Launch checklist rows #19 and #20.
3. **App and brief migration together.** `save_session_brief` can now return `suppressed`. An older app build that saves a brief directly throws on it, so ship the app with or before the migration.
4. **PR #56 before #58.** The iOS cross-session branch is built on PR #56.

## Session brief (`mvp/brief-forget`)

- **Lowercase names are not redacted.** Single-word matching needs a capital first letter, so a lowercase "dana" in a transcript gets through. Lowercase matching was left out because it would hit common words.
- **Removals made before the fix** are caught by their id slug only. Their aliases, first names and long names were never stored, so they can't be recovered.
- **A first name shared with another live entity stays visible** by design (forgetting one Priya keeps the other).
- **A removed entity whose name is a common word** ("Work", "Sleep") hides that word wherever it is capitalised, and a brief that uses it is deleted or not saved. The brief regenerates at the next close.
- **No check on the model's output.** Only the input is redacted. If the model invents a removed name from context, nothing catches it.
- **The hidden person still shows as "someone"** in the brief's input lists, which can read oddly.
- **The 2 MiB cap on one redaction call** can fail a brief (503) for a very long transcript. Unlikely in practice.
- **`supabase test db` was not run.** pgTAP files ran in rolled-back transactions on a throwaway local database. Run the full suite on a fresh local stack before merging.
- **The end-to-end memory eval was not re-run.** The 6/6 brief leak is not re-measured. A re-run needs `MEMORY_FRESH=1` and calls Gemini.

## iOS cross-session memory (`mvp/ios-cross-session`)

- **The retrieval request carries up to 500 earlier entities** every turn (an estimated 100–150 KB). It fails open (413 → empty memory). The long-term fix is `scope: user` retrieval on the server.
- **The headless turn finisher and catch-up extraction** (turns finished after a crash) don't use earlier memory, so they can still create duplicates.
- **Earlier entities carry no metadata**, so their aliases, gender and role don't reach the pseudonym (stand-in name) list.
- **Accents are not folded:** "Jose" in a transcript does not match a stored "José" (exact-name context only; retrieval may still find it).
- **Undoing a Remove** while earlier memory is loading can leave that person out of earlier memory until the session ends.
- **"Felix" alone** reuses `felix-navarro` only if retrieval returns his id or the transcript has the full name. Semantic alias linking (option B) is not built.
- **Earlier relations shown to the extractor** can now be superseded. That path is tested in Dart only, not against `commit_notebook` and `user_relations` in pgTAP.

## Tests and CI (`mvp/ci-green`)

- **3 pgTAP assertions fail** on the shared local database (`delete_empty_notebook_test`, `deletion_guard_test`). Most likely the database already has Phase 3 tables this branch doesn't define. Not confirmed; check on a fresh local stack.
- **Possibly flaky:** `journal_recall_test` and `off_the_record_test` failed once under load and passed in full runs.
- **An eval fix is left uncommitted** in `eval/stages/tracks/answer-prompt.mjs` (tool description and pinned SHA-256 brought in line with the app). Eval is out of MVP scope.
- **2 known failures in `eval/stages/tracks/attribution.test.mjs`** on main (eval, out of scope).

## Conversation encryption (`mvp/conversation-encryption`)

Finished for the MVP (2026-12-19) after seven review rounds. `flutter test` 1782/1782 (verified 2026-12-19).

- **Key recovery is the recovery phrase only** (owner decision, 2026-12-18). The key stays on the phone (ThisDeviceOnly). A new or reinstalled phone is restored by typing the 12-word phrase. **Losing the phone and the phrase loses the journal**; there is no escrow and no iCloud sync.
- **The key is made before its words are written down** (owner decision, 2026-12-23), so that nothing stands before a first conversation. The closing card and the home screen ask for the words until they are written down, and Privacy shows them again. Until then, losing the phone loses the journal, and there is no way to start again on a new phone except deleting the account.
- **A first conversation waits on the phone.** Finished before sign-up, it is kept in the Keychain for a day so that closing Lumen does not lose it. An older one is deleted the next time Lumen opens, not at the 24-hour mark.
- **A password reset link works only on the phone that asked for it**, and only once `lumen://auth/new-password` is on the Supabase redirect list ([password-reset.md](password-reset.md)).
- **What the server and Google still see, by design:** each turn's text goes to the extraction Lambda, the card and brief Lambdas and the Gemini Live broker, and from them to Google, to build memory, cards and briefs. The memory graph (people, places, relations, facts, Mem0 notes) is stored readable on the server so memory search works there. The privacy line says this.
- **Old accounts with plaintext rows** keep the privacy claim off until those rows are deleted (no on-phone migration, LM-106). Reset steps are in `docs/security/admin-access.md`.
- **Forget on one phone doesn't reach the others.** Other phones or a reinstall don't learn to redact the name in old sealed text (LM-96 not built).
- **One-word names are not erased from saved (sealed) words** (R34). They are still removed from everything Lumen reads. Names of two or more words are replaced with "someone" in saved transcripts and entries, live and in catch-up (LM-86).
- **A turn sent before a Forget, while offline, can reach the server with the name.** Its encrypted bytes must replay unchanged, so it can't be cleaned on the way out. The Forget is recorded as unfinished (a marker in the Keychain) and re-runs at app start, sign-in, return to the app and after any answered send, until it rewrites that turn. A phone that is never opened online again never finishes it.
- **Every other send is gated:** a change that still names a forgotten person is cleaned (people, links, text) before it is sent.
- **No connectivity listener:** a successful send stands in for "connection is back".
- **The card sealer's pending directory** is not cleared on sign-out.
- **Forget needs a connection to finish.** Offline, it blocks the name at once and says "We've stopped using their name. Finish forgetting when you're online"; the screen offers a retry.
- **The opt-in transcript-erase toggle** on the Forget screen now only covers legacy plaintext rows, and its wording needs owner approval.
- **Quotes from sealed entries are gone** from memory recall until on-phone search (LM-95); the graph and Mem0 notes still answer.
- **The privacy line is off in release builds** until the owner approves it, and shows only for accounts with keys and encrypted mode on.
- **Wording that needs owner review:** the Forget screen for encrypted accounts, the sealed-account Supabase line ("stored as ciphertext; the memory graph is readable; access limited by a written rule"), and the draft lines. "Cannot read" is limited to data at rest in our database; the AWS cache keeps extracted notes about a week, and Google keeps its own logs.
- **No independent audit** (LM-109) and the encryption code isn't open-sourced (LM-108). The claim is ours alone until then.
- **No padding** (decided 2026-12-12): exact ciphertext sizes are visible to the server.
- **Phone-to-phone key transfer, revocation and rotation** (LM-107) are not in the MVP.
- **`supabase test db` was not run**; pgTAP ran in rolled-back transactions with a private runner. **Not tested on a device or a live Supabase** yet.

## Integration branch (`mvp/integration`)

All four PRs merged in order (#59, #60, #56, #61, #62) with conflicts resolved; pgTAP 1824/1824 on a fresh local stack.

- **Encrypted accounts have no save-time name check on the brief.** The server can't read a sealed brief, so protection is the Lambda's redaction of its input and of the spoken opening line.
- **The spoken opening goes silent when a removed common word appears** ("Work", "May"): the speak step refuses any line the name check would change. The brief is still saved, without audio.
- **The card trusts the server-side check, not only the phone:** turns and candidate names are redacted, fail-closed.
- **Catch-up waits for earlier memory** when a turn corrects an earlier-session fact, for a bounded number of attempts, then commits without that correction (logged).
- **A forgotten person is no longer added back even as a bare relation end.**

## Mem0 (`mvp/mem0-merge`, PR #58 merged with #63)

Behind `MEM0_ENABLED` (Lambdas) and `MEM0_RECALL_ENABLED` (app), both off by default.

- **Notes are server-side free text.** Mem0 stores each turn as its own sentences in the `mem0` schema (pseudonymized, forgotten names redacted). They are not encrypted. Only policy and database roles protect them: `mem0_app` writes, `mem0_ro` reads for search and export, and neither can reach Lumen's tables. The API roles can't reach the `mem0` schema.
- **A first-time rebuild sends opened turns to the server.** For an encrypted account the phone opens its sealed turns with its own key, redacts and pseudonymizes them, and sends them to `/v1/memory/backfill`. The route redacts again (removed and forgotten names) and adds them to Mem0. This is the same text extraction already receives turn by turn, but sent again in bulk.
- **Remove and Forget both erase and rebuild.** Either one queues an erasure of the user's whole Mem0 store, and the phone then re-sends its journal. Each costs extra Gemini calls, about one Mem0 add per saved user turn. A repeated Forget (the unfinished-Forget re-run) does it again.
- **The erasure window.** Between a deletion, Remove or Forget and the end of its erasure, Mem0 recall and backfill are off for that user: search answers nothing and backfill returns a retryable `erasureOpen`. The queue is drained when an erasure is queued and swept every 5 minutes. A new turn naming a removed person can still add a note; search redacts it when the note is read.
- **The alerts.** An erasure that fails 10 times is not dropped; it is retried every 6 hours. `Mem0ErasureStuck` fires on such a row and `Mem0ErasureOverdue` on any erasure open longer than 15 minutes. pg_cron also wakes the drain every 15 minutes, and every run reports a heartbeat. `Mem0DrainHeartbeatAlarm` fires when none arrives for 30 minutes, which covers a broken pg_net, pg_cron or erase secret. It only exists when Mem0 is on.
- **A capped erasure blocks recall until someone fixes it by hand (release risk).** While an erasure of a user's store is at the attempt cap, Mem0 recall and backfill stay off for that user. The home screen shows "Memory recall is paused; we're looking into it." (`mem0_recall_status`). The graph's recall still answers. Retries every 6 hours may clear it; otherwise an operator has to find the cause (the stuck alarm), run the erasure and mark the row done.
- **Mem0's tables are made by migration.** `20261220000000` creates mem0ai 3.3.1's tables (owned by `mem0_app`), and the Lambdas skip mem0ai's start-up DDL. `mem0_ro` has USAGE and SELECT only. A mem0ai upgrade that changes its DDL needs a matching migration.
- **Owner setup.** Turn on login and set passwords for `mem0_app` and `mem0_ro`, then fill `echo-insights/mem0-db-connection` and `echo-insights/mem0-ro-connection`.
- **The database connection is verified.** The Lambdas check the certificate and host name against Supabase's bundled roots (`mem0-tls.mjs`), whatever `sslmode` the secret has. If Supabase moves to a root other than its 2021 or 2025 one, Mem0 stops connecting (recall falls back to the graph) until the new root is added.
- **Telemetry and logs.** mem0ai's PostHog telemetry is off (`MEM0_TELEMETRY=false`). Its `console.*` output is reduced to a level and an error class.

## Memory quality

- **Scores are local and on small samples:** LongMemEval slice 13/17 with 9/10 correct "I don't know", and the 48-probe memory eval. Neither has been re-run on staging.
- **Mem0 notes are free text** stored on the server (accepted as an MVP exception to "memory comes from the graph", 2026-12-18). They are not encrypted and are protected by policy (RLS, founder access lock) only.
- **Corrected values kept as separate entities** ("Dayton") are addressed on iOS by superseding; not re-measured.

## Privacy and operations

- **Founder access** is limited by `docs/security/admin-access.md` (a policy). It is not enforced by encryption for the memory graph.
- **RLS matrix 748/750** and **Forget pgTAP 48/48** were measured before these branches; re-run after merging.
- **The privacy line is a draft** and needs owner approval. `test/privacy_copy_test.dart` bans "can't read", so approving it means an exemption.
- **Second labeller** for the anchor set is not found yet; the 4 anchor batches still need owner confirmation.

## First-run introduction (`feat/first-run`)

- **Copy awaiting the owner before a release build** (the "Copy" lines of `docs/superpowers/specs/2026-12-21-first-run-design.md`):
  1. "When you open a new conversation, Lumen can pick up where you left off. It never messages you in between."
  2. "Maya is forgotten. Lumen won't bring them up again." and "Lumen will stop using this."
  3. "Lumen won't save what you say while this is on. Your voice still goes to Google so Lumen can answer."
  4. "Nothing from the introduction was saved."
  5. "Your conversations have their own key. It lives on this phone. Twelve words are your spare, so grab a pen and paper." and "Then your saved conversations stay locked for good, even for us. What Lumen remembers about people and places is stored separately." Release builds keep the earlier explanation until `ownerApprovedPrivacyCopy` (`lib/privacy/draft_copy.dart`) is set.
  6. "Lumen listens when the light is on. Only during a conversation, and you can pause the microphone at any time."
- **Needs a real iPhone, not yet checked:** the key step, the silent switch (the introduction's sound), and the audio of a first conversation. VoiceOver has not been heard on any device or Simulator: tests check only its labels and announcements. Reduce Motion was checked in tests and the Simulator.
- **The Simulator uses a test key.** It has no Secure Enclave, so Simulator builds seal the account's key with an ordinary Keychain key instead. That code is not compiled into iPhone builds. Real key protection can only be checked on an iPhone.
- **Simulator coverage** stops at `/auth/start`: no account was created, so the account, key and microphone screens are checked by widget tests and previews only.

## Deferred work (not in the MVP)

- Web app (LM-112) and the web LM-130 commit `2a99077`.
- Semantic alias linking (option B) for cross-session names.
- On-phone memory search (LM-95) and on-phone extraction (LM-94): replaced by server-side memory (decision 2026-12-14).
- Encrypting the fact tables and Mem0 notes.
- Phone-to-phone key transfer, revocation and rotation (LM-107).
- Open-sourcing and the audit (LM-108, LM-109).
