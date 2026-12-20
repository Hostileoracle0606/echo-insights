# Phase 3 rollout plan (LM-111)

**Status:** proposed, for the user to review · **Date:** 2026-12-12 · **Ticket:** LM-111 in `docs/phase3-device-keys-tickets.md` · **Spec:** `docs/superpowers/specs/2026-11-16-zero-access-journal-design.md` (sections 9, 11, 14, 16)

Nothing here has been built, deployed or pushed. Anything marked *(unverified)* was not checked against the code, a console or a device.

**Who does what.** **[Claude]** is work an agent does in a branch, locally, with review. **[USER ONLY]** is a deploy, a console or dashboard step, a device run, a contract or the audit: an agent prepares text and commands but does not run them, and no agent message counts as approval. This follows the rules in `docs/release-1-tickets.md` and `docs/security/launch-checklist.md`.

**Where this plan differs from the ticket.** LM-111's acceptance criterion says the plan is written into `docs/security/launch-checklist.md` as a new section. I wrote it here instead, as asked, and did not edit the checklist. Once the user has reviewed this file, a short pointer section in the checklist (or the content itself) is a docs-only follow-up.

---

## 1. Rules the plan keeps

1. **The release 1 deploy goes ahead unchanged.** Its order and its steps are `docs/security/launch-checklist.md` section 2 and `docs/security/release-1-deploy-runbook.md` (LM-120 staging, LM-125 production). Phase 3 neither waits for it nor edits it.
2. **The release 1 deploy must not paint Phase 3 into a corner.** Section 2 lists the few things to keep true.
3. **Phase 3 is additive first.** Nothing is removed from the server until the last stage, and only after every account that matters has migrated or a decision has been made about those that have not.
4. **Per-account flag.** An account moves forward one way: plaintext, then migrated. Before it migrates, switching the flag off restores today's behaviour. After it migrates there is no rollback for that account (the server can't decrypt), so fixes go forward.
5. **Copy follows shipping, per feature.** A Phase 3 claim appears only when it is true for that account (section 7). Never "keeps nothing". "We can't read your journal" only after migration is complete **and** the audit is closed.
6. **Staging first, every time.** Production is `bjoevzvsdlhlcjywpyfx`. The project `giyjrvixpbfnourkpsen` is a decoy and is never used (`release-1-deploy-runbook.md` section 0).
7. **No dates here** (LM-111 puts dates out of scope). Stages are gated by conditions, not by calendar.

---

## 2. Release 1: what stays, and what Phase 3 needs from it

The release 1 sequence stays as written: (A) 18 migrations plus the release 1 additions, in file-name order; (B) edge functions, then `cdk deploy`; (C) iOS build, then the web app. The LM-105 part 1 backup comes first. All of it is **[USER ONLY]**.

Things release 1 must keep true so that Phase 3 can follow:

| # | Condition | Why | Check |
|---|---|---|---|
| 1 | The LM-105 part 1 backup is taken before the first migration, with its location, retention and deletion date written down (`admin-access.md` or the incident log). | `…200` rehashes `entity_suppressions` one way. The backup also holds every journal in plaintext. | **[USER ONLY]** |
| 2 | No new column or table that stores journal text is added by a release 1 migration without being added to spec section 6. | LM-92 encrypts every text column; one it does not know about stays plaintext. | **[Claude]** reviews each new migration against spec section 6 before LM-120 |
| 3 | LM-102 and LM-103 (idempotent commits, launch catch-up) go in through LM-128 as planned. | Phase 3's retries and migration depend on idempotency (LM-93, 94, 99, 106 all list LM-102). Shipping them early means Phase 3 starts from them. | **[Claude]** LM-128 review |
| 4 | The AWS line in the app and on `/privacy` and `/security` keeps naming the extraction cache ("a cache for about a week", `lib/privacy/privacy_claims.dart:55-59`; the web copies at `src/routes/privacy.tsx:30` and `src/routes/security.tsx:30`). | The cache is real until section 6 removes it (spec section 16, item 10: keep it, name it). | Copy test already pins it |
| 5 | Release 1 builds contain no Phase 3 claim: no "key only your devices hold", no "we can't read". `paidTierVerified` is flipped only after LM-123. | Copy follows shipping. | `test/privacy_copy_test.dart`, checklist section 7 |
| 6 | The web app keeps working for every account after release 1 (it calls `commit_notebook` and `get_notebook_snapshot`, `src/lib/notebook-commit.ts:87,103`). | It stays out of Phase 3 (LM-112); it must keep working for unmigrated accounts and needs the locked notice for migrated ones (section 5). | **[Claude]** reads the web calls when LM-92 lands |

**What Phase 3 never needs release 1 to change:** the 18 migrations, the Lambdas' current routes, the pg_cron jobs. They keep running until stage 6.

---

## 3. The per-account flag

Proposal, to be fixed in LM-92 (the spec does not yet name the column):

- A server-side column on `profiles`, additive, default `plaintext`: **`plaintext`** (today), **`enrolled`** (internal or opted-in; keys and phrase exist, nothing converted), **`migrating`**, **`migrated`** (ciphertext confirmed, plaintext deleted). LM-106 owns the move to `migrated` and records it (ticket: "A per-account flag records completion. Copy (LM-110) reads it.").
- **What the flag is not:** it is an operator control and a record, not a security boundary. The server cannot prove an account's data is encrypted by reading a flag, which is why the pgTAP check in LM-106 ("no plaintext for that account") is the real evidence.
- **Who may enrol:** an allowlist at first (internal accounts), then everyone. A migration starts only when the user taps in the app; the flag does not start one for them.
- **Where it is read:** by the iOS app (which job to run, which copy to show), by the ciphertext-write RPCs (accept plaintext or ciphertext only as the flag allows), and by the handover Lambdas (they accept both modes).

Flag off before migration means: the app runs today's plaintext path; the new columns stay empty; nothing is lost.

---

## 4. Order of deploys

Every step below is staging first, then production, and every deploy is **[USER ONLY]**. Building and tests are **[Claude]**, local.

| Stage | What ships | Account state | Deploy order inside the stage | Rollback |
|---|---|---|---|---|
| **0** | Release 1 as above. | plaintext | (A) migrations, (B) edge functions and `cdk deploy`, (C) iOS, then web | Per the runbook |
| **1** | **Schema, additive only (LM-92).** New nullable ciphertext columns and the flag, ciphertext-only write RPCs, the per-user key tables. Opaque-id columns added beside the old slug ids. Nothing dropped, no existing RPC changed in meaning, and plaintext writes keep working. pgTAP covers old and new together (LM-100). | plaintext | **Migrations first.** No function or app depends on them yet, so applying them cannot break release 1 clients. | Leave the columns unused; they are inert. Down-migrations are not part of the plan. |
| **2** | **Functions and Lambdas that accept both modes** (LM-93 version-2 only for the card and brief, LM-94 handover for extraction, LM-95 and LM-96 server paths kept). They read the flag per account. The legacy plaintext paths stay. The extraction cache stays. | plaintext | **After stage 1 is live**, `cdk deploy` and edge functions. Running them before the migrations would call RPCs that do not exist. | Redeploy the previous version. |
| **3** | **The iOS build with keys, the recovery phrase and the on-device jobs (LM-90, 91, 93 to 99, 102 to 104, 107), off by default.** No Phase 3 copy renders. | plaintext (flag off) | **After stages 1 and 2 are live.** An app that expects the new RPCs against a database without them fails (the same lesson as `…200000` in the checklist). | Ship a build with the feature off; the flag stays off. |
| **4** | **Internal accounts migrate (LM-106).** | enrolled, migrating, migrated for the allowlist only | Flag on for named accounts. | Before migrated: flag off. After migrated: none, fix forward. |
| **5** | **Everyone else can migrate.** | each account moves when its owner starts it and it completes | Widen the allowlist, then open it. | As stage 4. |
| **6** | **Retire server text functions and pg_cron jobs, then the extraction cache.** `embed-reconcile`, `embed-entities`, the plaintext read paths of `retrieve-memory`, the plaintext forget and redaction functions, the version-1 paths of the card and brief, and the cache (section 6). | all remaining accounts are migrated, or a decision about the rest has been made (section 5) | Functions first, then SQL, then the cache. | Not reversible by design; see section 5. |

**Order of tickets, not dates.** Stage 1 needs LM-92; stage 2 needs LM-93 to LM-96 and LM-102; stage 3 needs the build tickets and LM-103/104; stage 4 needs LM-106 and LM-107. See the build-order table in section 8.

**Gates to enter each stage (all must pass):**

- Stage 1: the 18 migrations and the release 1 additions are live on production. pgTAP (LM-100) passes with old and new schema together.
- Stage 2: the stage 1 migrations are live and a staging round trip works for a plaintext account in both modes.
- Stage 3: **[USER ONLY]** device checks on a real iPhone: the Secure Enclave and Keychain items, reinstall behaviour, background and locked-phone behaviour (spec section 17 list; LM-90 and LM-104). The simulator has no Secure Enclave.
- Stage 4: LM-91 (phrase flow) and LM-102 are done; the LM-105 part 2 suppression conversion is done (LM-96 depends on LM-105); a **[USER ONLY]** dry run on a throwaway staging account, including an interrupted migration that resumes.
- Stage 5: the internal accounts have run on it for long enough that the user is satisfied (the length is the user's call); the web locked notice exists (section 5); no open defect in LM-106.
- Stage 6: section 5's decision on unmigrated accounts is made and recorded.

---

## 5. Accounts not yet migrated

- **They keep working exactly as today.** Their data is plaintext on the server, the legacy functions serve them, and the web app works for them. They see none of the Phase 3 claims. Stage 6 does not start while a migrated-or-not decision is open.
- **They are not "zero-access".** A plaintext account's data stays readable to the database and to us under the rule in `usClaim` (`privacy_claims.dart:77-80`). The Supabase and phone claims they see do not change.
- **Phase 3 means a migration needs their iPhone and their tap.** The server cannot migrate an account for them (no key). So some accounts will never migrate: abandoned installs, or users who never update. This needs a **[USER ONLY] decision before stage 6**: for example a published cut-off after which unmigrated accounts get a notice and then deletion, or a longer plaintext tail with the claim narrowed. The plan does not pick one. Until the decision, the legacy server functions and cron jobs stay.
- **The web app.** A migrated account's journal cannot be read in a browser (LM-112). The web app must show "This journal is locked to your iPhone." instead of calling `get_notebook_snapshot` and getting empty or broken results. The ticket says this notice is not ticketed for build. **Open point:** if any account can migrate before the notice exists, a user who then opens the web app sees a broken state. Proposal: gate stage 5 (everyone) on the notice being built and checked, while stage 4 (internal accounts, who know) may go first. **[USER ONLY]** to decide.
- **Plaintext backups.** The LM-105 part 1 backup is short-lived and has a deletion date. Supabase's own backups age out on the platform's schedule *(retention unverified: LM-105 part 1 records it)*. Until both are gone, plaintext copies of journals exist even for a migrated account. This does not change the per-feature gates below, but "we can't read your journal" must be checked against it before the audit closes (see section 7, row 6).
- **A second iPhone, or a restore.** A migrated account on a new phone needs the recovery phrase (LM-89 option B). The phrase-loss warning is shown from setup, regardless of migration (LM-91).

---

## 6. Removing the 7-day extraction cache

Spec section 16 item 10 (decided by the user): keep the DynamoDB cache until Phase 3 ships, name it in copy, remove it in the rollout. The cache is `GraphExtractionCache` (`infra/lib/infra-stack.ts:118-124`: TTL attribute `expiresAt`, `removalPolicy: RETAIN`). It holds the extraction patch (entity names, descriptions, relations, in stand-in names) plus a hash for 7 days (`infra/lambda/extract-graph/core.mjs:73-82, 402, 414, 498`, as cited in spec section 7).

**Preconditions (all required):**

1. LM-102 is live: extraction is keyed by turn id on the device, so a retry no longer relies on the cache for idempotency.
2. The build with that behaviour is out and, for the accounts that matter, adopted. An older build that retries through the Lambda just calls Gemini again, which is wasteful but harmless *(this assumes the Lambda treats a miss as a normal call: check in LM-94)*.
3. LM-94 is live: the handover Lambda for extraction does not need to read or write the cache.

**Steps, in order:**

| # | Step | Owner |
|---|---|---|
| 1 | Ship a Lambda that **stops writing** the cache and stops reading it (keep the hash check out of the path). Staging first. | [Claude] builds, [USER ONLY] deploys (`cdk deploy`) |
| 2 | Wait for the 7-day TTL to expire what is in the table, then more: DynamoDB's TTL delete is not instant and may run late *(AWS says typically within a few days: unverified, read the AWS documentation before relying on a number)*. | [USER ONLY] watches the item count in the console |
| 3 | Confirm the table is empty (item count and a scan of a sample) and that nothing reads or writes it (Lambda logs, CloudTrail). | [USER ONLY] |
| 4 | Remove the table from the stack. **Because the table has `RETAIN`, deleting it from CDK does not delete it.** Delete the DynamoDB table itself in the console or with the AWS CLI, once empty. Record the deletion date. | [Claude] edits `infra/` in a branch; [USER ONLY] deploys and deletes the table |
| 5 | Update copy **after** step 4 is confirmed: drop "and keeps the people, places and notes it pulls out of each turn in a cache for about a week" from `awsClaim` (`privacy_claims.dart:55-59`), from `src/routes/privacy.tsx:30` and `src/routes/security.tsx:30`, and from the privacy policy (LM-119) and `docs/security/ai-processing.md`. Copy follows shipping: the line stays until the table is gone. | [Claude] edits, copy tests updated; [USER ONLY] signs off and ships |
| 6 | Never replace it with "keeps nothing". Google may still hold what the Lambda sends it for a limited, unpublished period (spec section 7; R13). | rule |

Until step 4, the cache is named wherever the handover is described (spec section 7).

---

## 7. When each Phase 3 claim may appear

Rule for every row: **the claim renders only for an account that meets its condition**, through `PrivacyFeature` and `shipped` in `lib/privacy/privacy_claims.dart`, and `test/privacy_copy_test.dart` has a test for the gate. The building of this is LM-110; the table says what the plan expects of it. The wording is the user's to sign off.

| # | Claim | Appears when | Why this gate |
|---|---|---|---|
| 1 | Recovery-phrase loss warning ("If you lose all your iPhones and this phrase, your journal is gone for good...", spec section 14) | Always, from setup (LM-91), on every build that has the phrase flow | It is a warning about a risk, not a security claim. It must exist before any data depends on the phrase. |
| 2 | The Gemini Live line: voice and real names go to Google (`gemini-live-path.md`) | Always, and **wherever any storage-encryption claim is shown** | Encrypting storage does not change what Live sends. |
| 3 | The handover line ("To write your card, Lumen sends a version with names swapped out to our server for that one request. It isn't stored.") | When stage 3 is live and the account uses the handover | It must not say "keeps nothing". Until the cache is gone (section 6) the extraction patch is stored for 7 days, so the line is **not** "isn't stored" for extraction: the cache must be named alongside it until step 5 above. *(The draft in LM-110 says "It isn't stored." for the card; check it against extraction before it ships.)* |
| 4 | "The spoken opener uses the real name" | When stage 3 is live | True from the first build; spec section 14. |
| 5 | "Your journal is locked with a key only your devices hold" (spec section 14 prefers "Only your devices and your recovery phrase" for who can open it) | **This account's** migration (LM-106) is complete: flag is `migrated`, plaintext confirmed gone by the pgTAP check | Before that, the server holds plaintext for the account. |
| 6 | "We can't read your journal" | Row 5 holds **and** the independent audit (LM-109) is closed. **Open point for the user:** also confirm the pre-deploy backup is deleted and Supabase's platform backups have aged out, because until then plaintext copies exist (section 5). | The ticket gates on migration and the audit; the backups tail is an extra check I recommend, not in the ticket. |
| 7 | Phase 3 export, forget and erase lines ("the phone decrypts and builds the zip", "forget blocks a name forever") | The feature (LM-97, LM-96, LM-99) is live for the account **and** the account has migrated | Their behaviour differs before and after migration. |
| 8 | The security page statement that the key is not in iCloud Keychain and not in iPhone backups | When stage 3 is live **and** the Keychain and reinstall behaviour has been checked on a real device (spec section 17) | The claim is *(unverified)* until then. |
| 9 | Any claim on the web `/security` page about encrypted storage | **Not in Phase 3.** The web app keeps today's wording and its rule of going live only after the matching iOS build ships (LM-112). | The web cannot read encrypted journals. |

Things never to say, at any stage: "keeps nothing"; "we can't read it" for a plaintext account; "private" or "secure" next to the Live line; a claim about Google's retention of voice (*unverified*, `gemini-live-path.md` section 6).

---

## 8. Build order: which Phase 3 ticket depends on which

From the **Dependencies** line of each ticket in `docs/phase3-device-keys-tickets.md`. "Wave" is the earliest step at which all of a ticket's dependencies are done; tickets in a wave can run in parallel. Decisions (LM-85 to LM-89) are the user's.

| Wave | Ticket | Title | Owner | Depends on |
|---|---|---|---|---|
| 0 | LM-85 | Decision: Forget rule | User | none |
| 0 | LM-87 | Decision: on-device name parser | User | none (not needed by Phase 3) |
| 0 | LM-88 | Decision: Keychain accessibility class | User | none |
| 0 | LM-105 part 1 | Pre-deploy backup | User | none (due before the release 1 deploy) |
| 0 | LM-112 | Web app: note ticket | User | none |
| 1 | LM-86 | Decision: transcript erase default | User | LM-85 |
| 1 | LM-89 | Decision: second iPhone | User | LM-88 |
| 2 | LM-84 | Phase 3 design spec | Claude | LM-88, LM-89 |
| 3 | LM-90 | Key management module | Claude | LM-84, LM-88, LM-89 |
| 3 | LM-111 | Rollout plan (this file) | Claude | LM-84 |
| 4 | LM-91 | Recovery phrase flow and copy | Claude, User | LM-90 |
| 4 | LM-92 | Encrypted columns, ciphertext-only writes | Claude | LM-84, LM-90 |
| 4 | LM-108 | Open-source the encryption code | Claude, User | LM-90 |
| 5 | LM-95 | Embeddings and memory search on device | Claude | LM-90, LM-92 |
| 5 | LM-97 | Export decrypted on device | Claude | LM-92 |
| 5 | LM-98 | Auto-forget under encryption | Claude | LM-92 |
| 5 | LM-102 | Idempotency keys for every text step | Claude | LM-92 |
| 5 | LM-105 part 2 | Encrypted suppression entries | Claude | LM-90, LM-92 |
| 5 | LM-107 | Devices, revocation, key rotation | Claude | LM-89, LM-90, LM-92 |
| 6 | LM-93 | `close-session` card and brief under encryption | Claude | LM-92, LM-102 |
| 6 | LM-96 | Forget and redaction on device | Claude | LM-85, LM-86, LM-92, LM-105 |
| 6 | LM-103 | Launch-time catch-up | Claude | LM-102, LM-90 |
| 6 | LM-106 | Migrate existing journals | Claude | LM-91, LM-92, LM-102 |
| 7 | LM-94 | Extraction and graph merge on device | Claude | LM-92, LM-96, LM-102 |
| 7 | LM-99 | Opt-in transcript erase under encryption | Claude | LM-86, LM-92, LM-96, LM-102 |
| 7 | LM-104 | Background tasks on iOS | Claude, User | LM-88, LM-103 |
| 8 | LM-100 | pgTAP and test-suite rewrite | Claude | LM-92 to LM-99, in step with each (so it runs through waves 4 to 7) |
| 8 | LM-109 | Independent audit, pen-test scope | User | LM-108, the build tickets |
| 9 | LM-101 | Gemini Live voice path: state it | Claude | LM-110 (see the cycle note below) |
| 9 | LM-110 | iOS copy and claims, gated per feature | Claude, User | LM-91, LM-101, LM-106, LM-109 |

Notes on the table:

- **A dependency cycle in the ticket doc.** LM-101 lists LM-110 as a dependency, and LM-110 lists LM-101. They cannot both wait for the other. Resolution used here: LM-101's **statement** (`docs/security/gemini-live-path.md`, the spec section 13 paragraph and the screen copy) is written now, with no dependency; LM-110 **implements** the copy and the copy-test assertion. LM-101 is then closed by LM-110, not the reverse. This should be fixed in the ticket doc.
- **LM-100 is not a wave of its own.** Each of LM-92 to LM-99 brings its tests with it; LM-100 closes the remainder.
- **LM-105 is split by its own Dependencies line:** part 1 has none and is due before the release 1 deploy; part 2 needs LM-90 and LM-92. LM-96 needs the part 2 work.
- **LM-111 can run early** and is mostly independent (it needs only the spec).
- **LM-106, 109 and 110 are the long pole for claims.** The audit (LM-109) is external and its length is not under our control; LM-110's strongest claim waits on it.
- **Stage mapping:** stage 1 = LM-92; stage 2 = LM-93 to LM-96 server sides; stage 3 = LM-90, 91, 93 to 99, 102 to 104, 107 builds; stage 4/5 = LM-106; stage 6 = retire after the above.

---

## 9. User-only steps, collected

| Step | Where |
|---|---|
| Review and approve this plan; decide the open points marked "**[USER ONLY]** to decide" in sections 5 and 7 | here |
| LM-105 part 1: take the pre-deploy backup; record location, retention, deletion date; delete it on the date | release 1 deploy, `admin-access.md` |
| Run the release 1 deploy (LM-120 staging, LM-125 production) | `release-1-deploy-runbook.md` |
| Apply each Phase 3 migration to staging, then production (stage 1) | `supabase db push` per the runbook |
| `cdk deploy` and edge function deploys for stage 2, and for the cache removal | AWS and Supabase CLI |
| Ship each iOS build (TestFlight, App Store) | App Store Connect |
| Real-iPhone checks: Secure Enclave, Keychain classes, reinstall, background, locked phone, a second phone typing the phrase | device |
| A staging dry run of migration, including an interrupted one | device + staging |
| Choose the allowlist for stage 4 and decide when stage 5 opens | decision |
| Decide what happens to accounts that never migrate (section 5) | decision |
| Wait for the extraction cache TTL; confirm the table is empty; delete the table | AWS console |
| Book and run the independent audit (LM-109); close its findings | external |
| Check Supabase platform backup retention; confirm the plaintext backups are gone before the "can't read" claim | Supabase dashboard |
| Sign off every claim's wording (LM-110) and each flip in `shipped` | review |

## 10. Unverified in this plan

- The flag's name, column and states (section 3) are a proposal; the spec does not fix them.
- DynamoDB TTL timing (section 6, step 2).
- Whether an old build retrying extraction after the cache is gone behaves harmlessly (section 6, precondition 2): check in LM-94.
- Supabase platform backup retention (checklist item; LM-105 part 1).
- Which release 1 migrations, if any, add text columns (section 2, condition 2): I did not read the release 1 branch.
