# Zero-access journal (Phase 3): design

**Status:** proposed; revised 2026-12-13 to match the user's decisions of 2026-12-12 (`docs/superpowers/plans/2026-12-phase3-decisions-log.md`) · **Date:** 2026-11-16 · **Ticket:** LM-84 in `docs/phase3-device-keys-tickets.md` · **Replaces:** LM-59 to LM-62

Phase 3 puts each user's journal key only on that user's own iPhones, each wrapped by that phone's Secure Enclave, plus the user's recovery phrase. There is no iCloud Keychain sync and no escrow. The database then holds ciphertext, and the server cannot read a journal. This document is the one design the build tickets LM-90 to LM-107 follow.

**Revision 2026-12-13.** The envelope has no padding and no per-record salt, the phrase-only recovery is joined by phone-to-phone key transfer, and the decisions of 2026-12-12 are folded in. Sections 2.2 to 2.5, 3, 4.1, 4.2a, 4.5, 15 and 16 changed; the table at the end of section 1 lists every change. Phase 3 key management (LM-90) and the ciphertext schema (LM-92) are built on the branch `phase3/base`, not deployed or pushed. Everything else here is not built.

Nothing here is deployed or pushed. Anything marked *(unverified)* has not been checked against the code, a vendor's documentation or a device.

**Where the facts come from.** Four read-only research passes on 2026-11-16 (`main` at `8817bed`, 36 migrations): the final schema, the final SQL functions, every text-reading job and local file, and the crypto libraries plus Apple's documentation. Code references are `file:line`. Some line numbers inside very large function bodies are approximate.

---

## 1. Decisions this spec rests on

Already decided by the user (2026-11-16, recorded in the tickets):

| Ticket | Decision |
|---|---|
| LM-85 | Forget blocks a name forever. The device checks the block on every turn. |
| LM-86 | Forget always erases the name from the user's saved transcripts. (Open points: section 12.) |
| LM-88 | The key is readable after first unlock: `afterFirstUnlock`. |
| LM-89 (**revised 2026-11-16, again 2026-12-12**) | **No iCloud Keychain sync.** Each iPhone's Secure Enclave wraps that phone's copy of the master key. A new phone gets the key by typing the recovery phrase (option B) **or** by phone-to-phone transfer from a phone that already has it (option C, pulled into release 1 on 2026-12-12; approval with Face ID on the trusted phone plus a matching short code on both screens; needs its own security review, section 4.5). The earlier answer, iCloud Keychain sync with the phrase as fallback, is withdrawn. |
| LM-88 + LM-89 | So the Keychain class is `afterFirstUnlockThisDeviceOnly`, never synchronizable. The Secure Enclave key's access control allows use after first unlock with no Face ID (4.3). |
| D1, D2 | No web reading in Phase 3. No key escrow. |
| LM-87 | Open, and not needed here: no name parser in Phase 3. |

**Choices this spec makes that the user must approve** are collected in section 16. The three most consequential:

1. The Secure Enclave wraps each phone's copy of the master key, with no Face ID per use, and a new phone needs the recovery phrase (sections 4.1 to 4.3). **Decided by the user, 2026-11-16** (item 1 of section 16).
2. The crypto library is `cryptography` + `cryptography_flutter`. Its AES-GCM runs in Apple's CryptoKit. Its HKDF and Argon2id are pure Dart and have no independent audit (section 2).
3. Entity and relation ids become random. Today they are slugs of the name, so an "ids only" column still spells the name (section 6).

**Decisions since 2026-12-12** (the user's own answers; the log has the full wording and effects):

| Decision | Effect on this design |
|---|---|
| No padding | Section 2.5: record sizes are exact. The server sees each record's size. |
| One key with random nonces, no per-record subkeys | Sections 2.2, 2.3, 3: no `record_salt`; the envelope overhead is 45 bytes. |
| Phone-to-phone key transfer in release 1 | Section 4.5. Needs a ticket and its own security review. |
| Optional iCloud backup of the phrase; a user-chosen passphrase | Decide later. Not in release 1. |
| Ids and relation endpoints hidden inside the ciphertext | Section 6, unchanged from the proposal. |
| Turn journal sealed and kept out of backups; "Show my recovery phrase" later; reinstall keeps the key | Unchanged from the proposal (items 7, 8 and 15 of section 16). |
| `profiles.display_name` and `notebooks.conversation_mode` stay readable | Unchanged (item 12). |
| The server keeps its forget-list hash key | **Reverses the proposal in section 12.** The server can still test guessed names against old forgotten-name hashes. |
| Spoken opening line keeps the real name, and the privacy text says so | Section 14. |
| No real users yet; the old unlocked way is switched off when Phase 3 ships | Sections 5 and 6: no per-account coexistence is built. The migration (LM-106) only converts or recreates the user's own test accounts. |
| Web app: nothing for now | Section 15. No "locked" notice is built. Revisit before any real user can reach the web app. |
| No wait for old plaintext backups before the "we can't read it" claim | Section 14. The gate is migration complete and the audit closed. Holds only while no real user data enters the database. |
| Encrypt the four fact tables, after the main Phase 3 work | LM-129. Until then copy stays narrow. |
| Account-wide starting summary for a new notebook | New ticket. More of the journal reaches Google at the start of every conversation. |
| Stay on the paid Gemini plan and say it plainly | Section 14: "Google may keep it for a limited period." |
| Keep the fixed name list; no on-device parser | LM-87 closed for Phase 3. Forget must never depend on a parser. |
| Apache-2.0 licence; the encryption code in its own public repository | LM-108. |

---

## 2. Cryptography

**No custom cryptography.** Every primitive comes from a named library. Our code only composes them, and has known-answer tests.

### 2.1 Library and version

| Role | Choice | Version (pub.dev, checked 2026-11-16) |
|---|---|---|
| API and HKDF, Argon2id | `cryptography` (dint.dev, verified publisher) | 2.9.0, published 2025-11-21 |
| Native backend on iOS | `cryptography_flutter` | 2.3.4, published 2025-11-21 |
| Secure Enclave key and ECIES wrap of the master key | Apple's Security framework (`SecKeyCreateEncryptedData`, `SecKeyCreateDecryptedData`) through a small new Swift method channel in `ios/Runner` | OS-provided (iOS 16 deployment target, `project.pbxproj:482`) |
| Storing the wrapped blob in the Keychain | `flutter_secure_storage` (already a dependency, `^11.2.0`) | 11.2.0 |

- **AES-256-GCM** runs natively: `cryptography_flutter`'s iOS plugin calls CryptoKit's `AES.GCM.seal` (source: `CryptographyFlutterPlugin.swift` in github.com/dint-dev/cryptography). CryptoKit is Apple's.
- **HKDF-SHA256** and **Argon2id** run in pure Dart. `cryptography_flutter` lists no native Argon2id, and Argon2id arrived in `cryptography` 2.7.0 as a cross-platform implementation.
- **Audit status, stated honestly:** I found no independent audit of any of these Dart packages *(unverified: absence of evidence only)*. The AEAD path inherits whatever assurance CryptoKit has. HKDF and Argon2id are unaudited pure Dart. Mitigation: known-answer tests from RFC 5869 (HKDF) and RFC 9106 (Argon2id), and the independent audit (LM-109) scoped to cover this code.
- **Alternative, not recommended now:** `sodium` (libsodium over FFI; XChaCha20-Poly1305 and native Argon2id). libsodium's C library has a 2017 audit (Matthew Green for Private Internet Access, v1.0.12 and v1.0.13; results published August 2017). It needs Dart `^3.13`; `sodium_libs` 4.0.1 needs Flutter 3.44 or later. This repo's toolchain is Flutter 3.41.7. So libsodium means a Flutter upgrade first. The 2017 audit covers the C library at those versions, not the Dart bindings. If strict "audited primitives only" is required for Argon2id, this is the only route. It is a user decision (section 16).
- **Rejected:** `pointycastle` (pure Dart, not timing-hardened, last release 2025-02-19), and custom code.

### 2.2 Cipher and nonces

- **AEAD:** AES-256-GCM, 128-bit tag.
- **One key, random nonces (decided 2026-12-12).** Each record is sealed directly under its notebook key, the suppression key or the user-data key, with a fresh random 96-bit nonce. There is no per-record subkey and no `record_salt`. (The first draft derived a subkey per record; the user chose the simpler design.)
- **The nonce limit, stated plainly.** NIST SP 800-38D says to stay under 2^32 encryptions per key when nonces are random 96-bit values *(from memory; I could not read the PDF body, so unverified in this session)*. A journal will not realistically reach 4 billion saves under one key. Key rotation (LM-107, section 4.5) gives a new key and so resets the count, and the design relies on rotation, not on any counter. Wraps (MK, notebook keys) are rare and use their own random nonce.
- **HKDF still derives purpose keys.** The wrap key, the check key, the user-data key and its key id come from HKDF-SHA256 over MK with a fixed `info` string, and the recovery wrap key comes from the Argon2id output (2.6).
- **Retries replay bytes, they do not re-encrypt.** The server's idempotency ledger compares a hash of the payload (`notebook_commit_requests.request_hash`, today an unkeyed md5 over the whole plaintext change, `20260821000000_notebook_commit_module.sql:112`). Encryption is not deterministic, so a retry that re-encrypts would look like a changed payload and be refused. The device therefore encrypts once, stores the ciphertext in its turn journal, and resends identical bytes. The ledger hashes the ciphertext.
- Re-sending identical ciphertext is safe: it is the same message, not a reused nonce under different plaintext.

### 2.3 Envelope (one format for every encrypted column)

```
byte 0        format version (1)
bytes 1-16    key_id (uuid of the notebook key, the suppression key or the user-data key version)
bytes 17-28   nonce (random, 96-bit)
bytes 29-n    ciphertext (exactly as long as the plaintext)
last 16 bytes GCM tag
```

The header is 29 bytes, the smallest valid envelope is 45 bytes (empty plaintext), and the overhead is 45 bytes per record. The server checks only: version byte known, length at least 45 and within the cap, `key_id` is one of the caller's keys. It never decrypts. Size caps are the old character caps times 4 (UTF-8) plus 45; byte caps add 45. Example: an entry cap is (8000 + 100 x 64) x 4 + 45 = 57,645 bytes. A test vector built from the Dart module passes the server's shape check (`supabase/tests/envelope_probe.sql`).

### 2.4 Associated data (what each ciphertext is bound to)

`AAD = "lumen/v1", user_id, notebook_id, table, row_id, field_set, key_id, envelope_version`, **each field length-prefixed** (a 4-byte length, then the bytes) before joining, so no two different field lists produce the same bytes. (The first draft joined the fields with a bare `||`; the module length-prefixes them.)

- `notebook_id` is the all-zero uuid for user-scoped rows (the brief, the forget list). The key id in the AAD is the all-zero id for the master-key wrap and the check ciphertext, which belong to no notebook, suppression or user-data key.
- `field_set` names which payload it is (`"turn"`, `"entry"`, `"entity"`, …), so a card can't be passed off as a turn.
- Effect: a malicious or buggy server cannot move a row to another user, another notebook, another row, or another column kind. The tag check fails.
- **Key wrapping** uses `AAD = "lumen/v1/wrap", user_id, key_id, purpose, wrapping_key_version`, each length-prefixed.
- **Not bound:** a row's revision. So the server can still serve an *older valid version of the same row*, or withhold rows. Detection (section 9): the device remembers the highest notebook revision it has seen and warns if the server reports a lower one. Full rollback of a notebook together with its revision number is not detectable by this design. State it in the threat model.
- AES-GCM is not key-committing. That matters when a decryptor tries many keys; we try exactly one key per record (named by `key_id`), so it does not apply.

### 2.5 No padding (decided 2026-12-12)

Ciphertext length equals plaintext length plus 45 bytes, so the server learns each record's exact size. The first draft proposed padding each plaintext to the next multiple of 256 bytes; the user rejected it. Padding hid only small differences, not the order of magnitude, and the copy must not suggest sizes are hidden. Section 10 states what the server can see.

### 2.6 Recovery key derivation

| Item | Value |
|---|---|
| Phrase | 12 words from the BIP-39 English list: 128 bits of entropy plus a 4-bit checksum. 11 bits per word, 2048 words. |
| Entropy source | The OS CSPRNG (`Random.secure()`). |
| Use of BIP-39 | The word list and checksum only, for typo detection. We decode the phrase to its raw 16 bytes of entropy and do **not** use BIP-39's seed derivation (PBKDF2-HMAC-SHA512, 2048 rounds). That derivation is a weak stretch when entropy is already high, and it would tie the phrase to Bitcoin wallet derivation. |
| KDF | **Argon2id**, memory 64 MiB (65,536 KiB), iterations 3, parallelism 1, 16-byte random salt, 32-byte output. |
| Domain separation | `wrap_key = HKDF-SHA256(ikm = argon2_output, info = "lumen/v1/recovery-wrap")`. |
| Parameters stored | With the blob (section 3), so they can be raised later without breaking old phrases. |

- **Why these numbers:** RFC 9106 section 4 gives 2 GiB at t=1 as the first choice and 64 MiB at t=3 (p=4) as the memory-constrained one. OWASP's lowest options are 7 to 46 MiB at p=1. 2 GiB is not realistic on an old iPhone *(jetsam limit unverified)*.
- **Honest note:** the phrase already carries 128 bits, so brute force is infeasible whatever the KDF. Argon2id here is defense in depth and domain separation. Because of that, 19 MiB at t=2 (OWASP's second option) is also defensible if 64 MiB is too slow or too heavy.
- **Not measured.** Pure-Dart Argon2id timing on the oldest supported iPhone is unknown. LM-90 step 1 measures it, targeting about 0.5 to 1.5 seconds. If it misses, drop to 19 MiB / t=2 and run it in an isolate. Argon2id runs only at setup and restore.
- **Phrase words in the app:** the encoder and decoder are about 60 lines against BIP-39's published test vectors, with the 2048-word list embedded. This avoids an extra dependency. (`bip39_mnemonic` 4.1.0, verified publisher, is acceptable if the user prefers a package; `bip39` 1.0.6 is stale since 2021 and is not to be used.)

---

## 3. Key hierarchy

```
recovery phrase (12 words, 128 bits) ──Argon2id+HKDF──▶ wrap_key
                                                          │ wraps
                                                          ▼
                       master key MK (random 256-bit) ──── per phone: sealed to that phone's Secure Enclave P-256 key (ECIES),
                                                       blob in Keychain (afterFirstUnlockThisDeviceOnly, not synced)
                          │            │             │
              wraps       │   wraps    │    derives  │
                          ▼            ▼             ▼
       notebook key NK_n (random)   suppression key SK (random)   user-data key UK = HKDF(MK, "lumen/v1/user-data")
       one per notebook,            forget list (LM-105)          session brief, turn journal, anything user-scoped
       versioned
                          │
                          ▼ per record: random 96-bit nonce ──AES-256-GCM under NK (or SK, UK)──▶ ciphertext
```

- **MK** is random, never derived from the phrase. It can therefore be rotated independently of the phrase, although after a device revocation the phrase is changed too (section 4.5).
- **NK_n:** one per notebook. Limits the blast radius of one key and lets a deleted notebook's data be crypto-shredded (delete the wrapped key).
- **SK:** separate, as LM-84 requires, so the forget list does not depend on any notebook key.
- **UK** is derived, not stored: nothing user-scoped needs its own rotation schedule yet.
- **Where the wrapped keys live on the server:** two small tables (final DDL is LM-92's).
  - `key_bundles` (`user_id` primary key): `wrapped_master` (MK sealed under `wrap_key`), `kdf` (algorithm, memory, iterations, parallelism, salt, version), `mk_version`, `check_ct` (a known constant sealed under a key derived from MK, so a device can tell it holds the right MK), `created_at`.
  - `wrapped_keys` (`key_id` primary key): `user_id`, `purpose` (`notebook` or `suppression`), `notebook_id`, `wrapped` (the key sealed under MK), `mk_version`, `created_at`, `retired_at`.
  - Both are owner-select by RLS and written only by RPCs that check shape and size.
- **What a database leak gives an attacker here:** `wrapped_master` plus the KDF parameters. To use it they must guess a 128-bit phrase through Argon2id. They get nothing from `wrapped_keys` without MK.
- **Creation:** at first launch after the feature is on for the account, the device generates MK and the phrase, shows the phrase (LM-91), creates this phone's Secure Enclave key, stores MK and the phrase entropy as the wrapped blob (4.1), uploads the bundle, and creates `SK`. Each `NK_n` is created when its notebook is created (or at migration, LM-106).
- **Showing the phrase later (LM-91):** the device keeps the phrase's 16 bytes of entropy inside the same Secure-Enclave-wrapped blob as MK. Whoever can unwrap MK can unwrap it, so this adds no new exposure on that phone. A lost phone does hold the old phrase, which is why a revocation changes the phrase (4.5). **Decided 2026-12-12: show it again behind Face ID.**

---

## 4. Protecting the keys

### 4.1 Per-device protection: the Secure Enclave key and the Keychain item

**Decided (user, 2026-11-16, reversing the earlier iCloud-sync choice; reason in section 16, item 1):** no iCloud Keychain sync. Each iPhone holds its own copy of the master key, wrapped by a key in that phone's Secure Enclave. A new iPhone gets the key by the recovery phrase (LM-89 option B) or by phone-to-phone transfer from a phone that already has it (option C, added to release 1 on 2026-12-12, section 4.5).

**Two items per phone:**

| Item | What it is | Attributes |
|---|---|---|
| **Device wrapping key** | A NIST P-256 private key created inside the Secure Enclave, one per phone, never exportable. Created through the Security framework with `kSecAttrTokenIDSecureEnclave`. | Access control `.privateKeyUsage` **only**: no Face ID, no passcode prompt per use. Accessible class `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (LM-88). *(unverified: that the Secure Enclave accepts this class together with `.privateKeyUsage` alone; Apple's sample code uses `WhenUnlockedThisDeviceOnly` with biometry. Test on a real phone in LM-90.)* |
| **Wrapped secrets blob** | The master key MK plus the 16 bytes of phrase entropy (section 3), sealed to the device key's public half. | Generic password, service `lumen.key.device.v1`, account = the user id. `first_unlock_this_device` (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`). **Not** synchronizable. |

- **How MK is wrapped:** ECIES with the device key: encrypt with the public key (`SecKeyCreateEncryptedData`), decrypt inside the Secure Enclave (`SecKeyCreateDecryptedData`). The algorithm is Apple's cofactor ECDH, X9.63 KDF with SHA-256, AES-GCM (`eciesEncryptionCofactorVariableIVX963SHA256AESGCM`). *(Algorithm constant and ECIES use with Secure Enclave keys not confirmed on a fetched Apple page: unverified.)*
- **New native code.** `flutter_secure_storage` can't create Secure Enclave keys. A small Swift method channel in `ios/Runner` does it (the repo already uses this pattern: `lumen/file_protection`, `lumen/name_recognizer`, `lumen/privacy`, `lumen/install`; `ios/Runner/AppDelegate.swift:58-97`). It uses only Apple's APIs, so the cryptography is not ours, but the bridge is our code. It goes in the open-sourced folder (LM-108) and the audit scope (LM-109).
- **When the app starts:** one ECIES decrypt gets MK, which stays in memory for the life of the process. Nothing writes MK or the phrase entropy to disk in the clear.
- **Never synchronizable:** neither item can sync. Apple's keychain page says `ThisDeviceOnly` items are bound to the device UID and do not migrate (and, for `WhenPasscodeSetThisDeviceOnly`, do not sync). So **the key does not travel in an iCloud or iTunes backup, and a restore onto a new phone has no key**: the user types the phrase there or approves a transfer from another phone.
- **The Simulator has no Secure Enclave** *(well known; verify)*. Tests use a fake key store behind the module interface (LM-90 already requires a fake). The Secure Enclave path is device-tested, and LM-107's two-device test needs two real phones or a software fallback that is clearly labelled as such.
- **Existing items stay as they are.** The name map, forgotten-name hashes and forget marker stay `first_unlock_this_device`; app lock stays `unlocked_this_device` (`lib/services/pseudonym_store.dart:17-23`, `lib/security/app_lock.dart:77-98`).
- **Reinstalling the app on the same phone.** Keychain items normally survive app deletion. `wipeKeychainOnFreshInstall` (`lib/security/fresh_install.dart:44-74`) deletes a fixed list of keys (`lumenKeychainKeys`). Rule: the wrapped blob and the device key are **not** added to that list, so a reinstall does not force the phrase. The account is part of the item (account = user id), and `check_ct` (section 3) proves a blob matches the signed-in account, so a different account on the same phone can't use another account's blob. Add a test that sign-out and fresh-install leave both items, and that a blob for another user id is ignored. **Decided 2026-12-12: keep the key on reinstall.**

### 4.2 No iCloud Keychain sync: what the claim now depends on

The key is not placed in iCloud Keychain. Apple's iCloud is therefore **not** part of the trust story, and the claim no longer depends on the user's Apple Account, its two-factor setup, or the iCloud security-code escrow.

What it depends on instead:

- **The phone and its passcode.** The key is held in that phone's Secure Enclave and Keychain (see 4.3 and 4.4 for what that does and does not stop).
- **The recovery phrase**, and, from a phone that already has the key, a transfer. Anyone who has the phrase and can sign in to the account can recover the key. We say so plainly, and the phrase is never in a backup, the clipboard or a screenshot (LM-91).
- **Device backups.** `ThisDeviceOnly` items are not carried in iCloud or iTunes backups (Apple's Keychain data protection page: https://support.apple.com/guide/security/keychain-data-protection-secb0694df1a/web). So an Apple backup of the phone does not contain the key. (It can contain the turn journal's *ciphertext*, and the other local files in 4.6.)

**What this costs the user, plainly.** With iCloud sync, a second iPhone "just worked", and Apple's recovery could rescue a user who lost their only phone. Without it:

- Every new or replacement iPhone needs the **12-word recovery phrase**, or an approval on another phone that already has the key (4.5), including after an upgrade or a restore from backup.
- If the user loses **all** their iPhones and has not kept the phrase, the journal is gone for good. With one phone, that is one lost phone and no phrase. An optional iCloud backup of the phrase and a user-chosen passphrase were considered and are **decided later**, not in release 1.
- The setup flow, the "add a phone" screen and the security page say this in plain words (section 14, LM-91).

### 4.2a Rejected: iCloud Keychain sync (history)

The first 2026-11-16 answer to LM-89 was option A: a synchronizable Keychain item (`afterFirstUnlock`, `kSecAttrSynchronizable`), with the phrase as fallback. It would have made a second iPhone seamless, and it rested on Apple's end-to-end encrypted iCloud Keychain, the user's Apple Account with two-factor, device passcodes and Apple's escrow recovery (SMS plus security code, 10 attempts). It could not use the Secure Enclave, whose keys are device-bound. It was withdrawn for option B. Option C (phone-to-phone transfer) was added to release 1 on 2026-12-12.

### 4.3 The Secure Enclave

LM-84's scope said "Secure Enclave wrapping of the master key". With sync dropped, that is now the design.

- The Secure Enclave works only with NIST P-256 keys and cannot hold an AES key *(Apple developer documentation, "Protecting keys with the Secure Enclave"; page not fetched directly, so unverified)*. So it does not hold MK. It holds a P-256 key that wraps MK (ECIES).
- Its keys are non-exportable and tied to the device's UID (Apple's Secure Enclave page, https://support.apple.com/guide/security/secure-enclave-sec59b0b31ff/web). Hence the wrapped blob is useless on any other phone, and hence the phrase is the only way to a new one.

**What it protects, and what it costs, in plain words.**

- **No Face ID or passcode prompt per use.** Background work has to decrypt while the phone is locked (LM-88), so the key's access control must allow use after first unlock without user presence. That means **any code running as Lumen on a phone that has been unlocked once since restart can ask the Secure Enclave to unwrap the key.** The Secure Enclave does not add a barrier against that.
- **What it does add:** the key can't be *copied off* the phone. A copy of the disk, the Keychain database, or a backup gives an attacker the wrapped blob but not the Secure Enclave key that opens it. That matters for stolen disk images and extracted Keychains, not for a running, compromised app.
- **Other costs:** a native Swift bridge that must be audited; a new failure mode (if the Secure Enclave key is lost, for example by erasing or restoring the phone, the blob is dead and the phrase is needed); no Simulator support (4.1); one decrypt at each launch.
- **Why not require Face ID per use?** It would stop background catch-up (LM-103, LM-104) and would prompt during a live session. LM-88 chose "readable after first unlock", so this is the consequence.

**Does a Secure Enclave key work while the phone is locked?** *(Findings relayed from another session, 2026-11-16; I did not re-read these pages myself.)*

- Apple's "Keychain data protection" page (https://support.apple.com/guide/security/keychain-data-protection-secb0694df1a/web) says after-first-unlock items are available after the first unlock since boot and that background-refresh apps can use the class; when-unlocked items only while unlocked; `ThisDeviceOnly` variants never sync; and Secure-Enclave-protected secrets always round-trip through the Enclave, which evaluates any access-control constraints (user presence, biometry, passcode).
- **No Apple sentence says outright** that a Secure Enclave key with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` can be used while the phone is locked *(unverified)*.
- Developer reports, none confirmed by an Apple engineer: Apple Forums thread 666408 (decrypt failed while locked with -25308; the poster's own diagnosis was a stale key made earlier under a `whenUnlocked` policy and reused through the same application tag, fixed by a new tag); threads 697263, 744785 and 692355 report -25308 in the background or while locked even with the right class, some unexplained.

**Design consequences:**

1. Create the key with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` and access control `.privateKeyUsage` **only**. No `.userPresence`, biometry or passcode flag on this key: they block background use. App lock stays a separate layer.
2. **Version the key's application tag** (for example `lumen.key.device.v1`). Keychain items survive uninstall, so an older, stricter key could otherwise be reused silently. On any change of policy, use a new tag and re-wrap MK under a new key.
3. **Device acceptance test (LM-90):** (a) lock the phone and unwrap a notebook key from a background task; (b) after a reboot, before the first unlock, unwrapping must fail (expected); (c) after one unlock, it must succeed. Record the results in the ticket.
4. **If it proves unreliable,** text jobs wait until the next unlock ("delay, not loss", section 9), and no copy promises background completion.

### 4.4 The tradeoff of `afterFirstUnlock`, in plain words

- **What it buys:** the app can decrypt while the phone is locked, as long as it has been unlocked once since the last restart. Background work (LM-104) can finish a card or an extraction, and the turn journal can be written after the screen locks.
- **What it costs:** see 4.3. The key is usable by code running as Lumen even when the phone is locked. Someone who steals a phone that has been unlocked since it last restarted, and who can run code on it (an exploit, a jailbreak), is closer to the key than they would be with `whenUnlocked`. Whether commercial forensic tools do better against a phone in that state is a claim I did not verify *(unverified)*.
- **After a restart:** until the first unlock, the key can't be used. Background tasks that start in that window get `errSecInteractionNotAllowed` (-25308) *(Apple forum reports; no single Apple statement)*. Jobs must treat it as "wait", not "fail" (section 9).

### 4.5 Adding a device, rotation and revocation

**Adding or replacing a phone.** Sign in, then type the recovery phrase. The app downloads the account's `key_bundles` row, derives `wrap_key` from the phrase (section 2.6), unwraps MK, verifies it against `check_ct`, creates this phone's Secure Enclave key, wraps MK for it and stores the blob. Nothing else is needed from any other phone.

**Adding a phone by transfer (option C, release 1; own ticket and security review still to be written).** The new phone, signed in, asks to join. The server relays only ciphertext between the two phones and cannot read or forge it. The user approves on a phone that already holds the key, with Face ID, after checking that the same short code shows on both screens (this ties the approval to the right new phone). The trusted phone seals the keys to a one-time key from the new phone; the new phone then creates its own Secure Enclave key and wraps MK as in the phrase path. Open points the review must settle: how the one-time key exchange is bound to the code, expiry and attempt limits, what the server can do to cause a wrong approval, and whether remaining phones can receive a new phrase this way after a revocation (until it is settled, assume they retype it).

| Event | What happens |
|---|---|
| **Notebook key rotation** | Create `NK_n'` with a new `key_id`. New writes use it. Old rows are re-sealed lazily by catch-up (LM-103). `NK_n` is kept, wrapped, until no row names its `key_id`; then its `wrapped_keys` row is deleted (crypto-shred). Every phone can do this, since each holds MK. |
| **Master key rotation (no revocation)** | New random MK'. Re-seal every `wrapped_keys` row and the `key_bundles` row under MK'. The other phones do not have MK'. They find out because `mk_version` or `check_ct` no longer matches, and **they ask for the phrase** (the bundle is re-wrapped under a key from the same phrase, new salt). |
| **Phrase change** | New phrase, new salt, re-wrap MK. The old phrase no longer opens the new bundle. |
| **Revoking a device** (LM-107) | 1. Sign out its Supabase session (the device list, LM-58) so it can no longer fetch ciphertext. 2. Rotate MK and every notebook key, **and change the phrase**. Each phone also holds the phrase entropy (section 3), so a lost phone holds the old phrase. 3. Every remaining phone asks for the new phrase once. 4. Re-seal the keys; old rows re-seal lazily. |
| **Account deletion** | Delete the rows (already done by deletion). Keys vanish with the key tables. The phone's device key and blob are deleted too. |

**Why rotation can't be handed to the other phones silently.** If the new key were sealed under the old key and left on the server for other phones to pick up, the revoked phone (which still holds the old key) could pick it up too. That is why a revocation also needs a new phrase on each remaining phone. Whether the transfer path can carry that phrase safely is for the transfer ticket's security review; until then each remaining phone retypes it.

**What a revoked phone can still read, plainly:** anything it already downloaded and has the keys for. Rotation protects *new* data only. With iCloud Keychain out of the picture, there is no second route by which the revoked phone could receive the new key: the earlier "iCloud catch" no longer applies.

### 4.6 Local files that hold plaintext or keys

Current state (research of `lib/` and `ios/Runner`) and what Phase 3 does:

| Store | Today | Phase 3 |
|---|---|---|
| **Turn journal**, `Application Support/turn-journal-v1/<notebookId>.json` (`lib/services/turn_journal_service.dart:74-77, 186-201`): real turn text and the prepared commit | Plaintext. `completeUnlessOpen` (`:188, :254-255`). **Not** excluded from iCloud/iTunes backup (no call; confirmed: the only `excludeFromBackup` callers are `shared_log.dart`). | Contents sealed under UK before writing (prepared commit stored as ciphertext, section 2.2). Class **`completeUntilFirstUserAuthentication`**, because `completeUnlessOpen` files can't be opened by a locked-phone background task, and decision A wants background completion. Excluded from backup. A backup holding plaintext journal text would sit in the user's iCloud account in a form Apple can read unless the user has Advanced Data Protection *(verify before claiming)*. Approval item. |
| **"What Lumen shared" log**, `shared-log-v1/` (`lib/services/shared_log.dart:114-124, 438-454`): model requests as sent, names swapped; the `briefSpeak` entry carries a real name | `NSFileProtectionComplete`, excluded from backup, 7-day retention. A file that can't be protected is never written (`:524-529`). | **Gap:** while the phone is locked, a `Complete` file can't be written, so a background catch-up request would leave no log entry. LM-104 must decide: relax this one file to `completeUntilFirstUserAuthentication`, or write entries when the app next opens. Not decided here. |
| **Export zip** in `tmp/` (`lib/services/markdown_export.dart:599-648`) | `NSFileProtectionComplete`, swept after 1 hour and at launch. | Unchanged. Copy must still not say "deleted immediately" (LM-97). |
| **Keychain: name map** (real names), forgotten hashes, forget marker | `first_unlock_this_device` | Unchanged. The forgotten-hash item is migrated into the encrypted forget list (LM-105). |
| **Keychain: app lock, quiet mode** | `unlocked_this_device` | Unchanged. |
| **Keychain: wrapped master key and phrase entropy; Secure Enclave device key** | none today | New: `afterFirstUnlockThisDeviceOnly`, not synchronizable, not in backups (4.1). |
| **Supabase session** (access and refresh tokens) | `supabase_flutter` default storage, no override at `lib/main.dart:25-28`; believed to be UserDefaults *(unverified)*, under the app's default `NSFileProtectionComplete` entitlement (`ios/Runner/Runner.entitlements:9-10`) | **Open point for LM-104:** a background task on a locked phone may be unable to read tokens stored under `Complete`, and so cannot call the server at all. Check on a device; if so, move the session to a Keychain item with `afterFirstUnlock` (not synchronizable). |
| **Decrypted graph / vectors cache** | none | In memory only in the first release. A persistent local cache is a measurement-driven follow-up (LM-94, LM-95), and would be sealed under UK. |
| **Default for new files** | `com.apple.developer.default-data-protection = NSFileProtectionComplete` | Any file a background task must read or write needs its class set deliberately. List them in LM-104. |
| **Logs** | `vlog` → `debugPrint` in debug only; safe-log allowlist on the server | The key-handling code must never log key bytes. LM-44's scan covers the new folder. |

---

## 5. Per-user scoping

- Every key is random per user. No key, salt or derived value is shared between users, and no server secret takes part in any key.
- `user_id` is in every ciphertext's associated data. A row copied under another user fails the tag check.
- The database therefore holds, per user, ciphertext that only that user's MK can open. A backup (Supabase's or a manual one) holds the same thing.
- **A backup taken before a user migrates holds plaintext for that user** (LM-105 part 1, LM-106). "We can't read it" is false for an account until its migration is complete and the plaintext is deleted. Old platform backups age out under the platform's retention *(unverified: Supabase's retention on this plan)*. **Decided 2026-12-12: no wait for backups to expire**, because the database holds only mock data. That holds only while no real user data enters the database before Phase 3 ships.

---

## 6. Data: every column that holds journal text today

The research read all 36 migrations. Only two columns have a database CHECK length cap (`conversation_turns.turn_id`, 1 to 128 characters: `20260928000000_conversation_turns.sql:8`; `conversation_turns.text`, 1 to 20,000: `:11`). Every other cap is inside an RPC body (`20261104000000_rpc_input_caps.sql:30-35, 64-97`; `…0700_reconcile_rpc_caps.sql:42-65`; `20261107000000_brief_without_audio.sql:24-30, 52-86`). There are no GIN, trigram, full-text or generated columns.

**The design rule.** Each row that holds text gets one `payload` column: an envelope (section 2.3) holding every text field and every derived field of that row, as JSON. The server keeps only what it needs to find, order, delete and cap rows: ids, owner, timestamps, revision. Each table gets `enc_v` (0 = legacy plaintext, 1 = envelope) so plaintext and ciphertext coexist during migration (LM-92, LM-106). Once an account is flagged encrypted, an RPC refuses a plaintext write for it.

**Decision key:** **CT** = becomes ciphertext (inside `payload`); **KEEP** = stays plaintext metadata; **DROP** = removed; **OPAQUE** = stays a column but the value changes to something random.

### 6.1 Tables

| Table . column | Holds today | Decision | Note |
|---|---|---|---|
| `notebooks.title` | user or AI title | CT | Written directly by the client today (`lib/services/supabase_service.dart:30-108`) and by `save_session_card`. Goes through an RPC that takes ciphertext. |
| `notebooks.summary` | AI summary | CT | |
| `notebooks.title_source` | `ai`/`user`/`auto` | CT | No server use. |
| `notebooks.mode_context` | per-mode inputs (week-of date, scheduled-session id) | CT | |
| `notebooks.ended_at`, `duration_seconds` | session length | CT | Length of a session is a leak and has no server use. *(unverified that nothing server-side reads `ended_at`; grep before the migration.)* |
| `notebooks.entity_count` | count | DROP | The server can count rows; the device keeps its own. |
| `notebooks.started_at`, `updated_at`, `created_at`, `archived_at`, `revision`, `transcript_forgotten_at` | times, counter, flag | KEEP | Needed for ordering, optimistic concurrency, the auto-forget flag. Leaks listed in section 11. Index `notebooks_user_started_idx` stays. |
| `notebooks.conversation_mode` | one of 5 modes | KEEP (first release) | Used by an index (`…1021_conversation_modes.sql:23-24`) and the card stale-check. Moving it is a follow-up. |
| `journal_entries.text` | the user's entry | CT | The in-database redaction trigger (`20261112100000_forget_everywhere.sql:83-85`) is dropped. |
| `journal_entries.context_text` | text with forgotten names replaced | DROP | Computed by a trigger on plaintext. The device builds what the model sees. |
| `journal_entries.entity_ids`, `relation_ids` | provenance slugs | CT | They link an entry to the entities it produced. |
| `journal_entries.created_at`, `id`, `notebook_id`, `user_id` | | KEEP | `created_at` drives auto-forget. |
| `conversation_turns.text` | the user's and the assistant's words | CT | |
| `conversation_turns.context_text` | redacted copy | DROP | |
| `conversation_turns.turn_id` | client-chosen id | KEEP | Must be a random uuid, never derived from text *(unverified what the client generates; check at the insert call, which the research did not locate)*. |
| `conversation_turns.speaker`, `input`, `spoken_at`, `created_at`, `user_id` | | KEEP | `speaker` is used by `get_session_brief`'s "returning" flag. |
| `entities.id` | slug of the **name** (`_slugify`, `20261104000800_forget_scope.sql:49`) | **OPAQUE** | Random uuid chosen on the device. A slug "can spell a forgotten name" (`…forget_everywhere.sql:10-11`). Existing rows are re-keyed in LM-106 (new row, old row deleted). |
| `entities.name`, `description`, `description_source`, `metadata`, `questions`, `type`, `mentions`, `first_seen`, `last_seen` | | CT | Index `entities_user_name_idx (user_id, name)` (`20260518000000_initial_auth_and_vault.sql:114`) is dropped. |
| `relations.id` | `<source>__<label>__<target>` (`20260821000000_notebook_commit_module.sql:323-325`) | **OPAQUE** | Random uuid. |
| `relations.source_id`, `target_id`, `label`, `metadata`, `superseded_at` | | CT | Endpoints inside the ciphertext so the server can't see the graph's shape. The server can no longer check that endpoints exist; the device does. |
| `relations.created_at` | | KEEP | |
| `follow_ups.question`, `reason`, `target_entity_ids`, `answered` | | CT | |
| `asked_questions.question`, `target_entity_ids` | | CT | The "newest 30 per notebook" trim moves to the device. |
| `follow_ups.created_at`, `asked_questions.asked_at` | | KEEP | |
| `entity_embeddings.embedding` | vector(384) | CT (as a blob) | Embeddings can be partly turned back into text (`2026-11-04-privacy-first-design.md` section 1). Stored encrypted so a second phone or a reinstall doesn't re-embed everything; about 1.5 KB per entity *(size: 384 float32; the cost is not measured)*. The `<=>` search runs on the device. Alternative (local only) is in section 10. |
| `entity_embeddings.content_hash` | unkeyed SHA-256 of `name\ndescription` (`supabase/functions/embed-entities/handler.ts:7-13`), dictionary-attackable | DROP | The staleness check moves inside the ciphertext. |
| `entity_embeddings.embedding_model` | model id | KEEP | |
| `session_cards.card` | card JSON | CT | 65,536-byte cap (`…0700_reconcile_rpc_caps.sql:42,61`) becomes a ciphertext-size cap. |
| `session_cards.source_revision`, `conversation_mode` | | KEEP | The stale check needs them. |
| `session_briefs.brief` | `{focus, openingThread, openingLine}` | CT | |
| `session_briefs.audio` | PCM of the opening line | CT | Speech of the line; sealed under UK. The exact length leaks the line's length (no padding, 2.5). |
| `session_briefs.sample_rate`, `source_revision`, `source_notebook_id`, `created_at`, `played_at` | | KEEP | |
| `profiles.display_name` | the user's name | KEEP (open) | Account metadata, also in `auth.users.raw_user_meta_data` (`…initial_auth_and_vault.sql:29`). The server sees it today and still will. Option: stop collecting it. Approval item. |
| `profiles.transcript_retention_days`, `…offered_at`, `privacy_screen_seen_at` | settings, timestamps | KEEP | Auto-forget needs the retention number. |
| `entity_suppressions` (`entity_hash`, `kind`, `match_inside`, `name_words`) | HMAC of the slug under a **server-held** per-user key (`…forget_person.sql:59-66`) | **replaced** by `forget_entries` | One row per forgotten name: random id, `created_at` (KEEP), `payload` (CT: the normalized slug, the variants, `kind`, `match_inside`, `name_words`) under SK. The `forgotten_marker` RPC counts rows and reads the newest `created_at`, as today. |
| `suppression_keys.key` | the server's HMAC key | **KEEP** | Decided 2026-12-12: the server keeps it (section 12). Was DROP in the first draft. |
| `forget_erase_jobs` | `entity_hash`, `hashes[]`, cursor columns (`last_turn`, `last_entry_id`), counts | CT job record | `payload` holds hashes and cursor; the server keeps id, owner, `created_at`, a count. The unique `(user_id, entity_hash)` goes. |
| `notebook_commit_requests.request_hash` | md5 of the whole plaintext change | KEEP, **re-defined** | SHA-256 over the ciphertext bytes (section 2.2). |
| `notebook_commit_requests.result` | status, revision, ids | KEEP | Contains ids only (`suppressedIds` already stripped). |
| `conversation_runtime_sessions`, `_inbox` | checkpoints and observations (likely user words) | DROP | Per `docs/security/admin-access.md:45` nothing calls it *(unverified outside the repo)*. If anything ever does, observations must be ciphertext. |
| `retrieve_rate_limits` | per-user counters | KEEP or DROP | Goes with `retrieve-memory` if that function is retired. |
| Views `user_entities`, `user_relations` | merge across notebooks by slug | DROP | The device builds the merged graph. |
| New: `key_bundles`, `wrapped_keys` | | new | Section 3. |

### 6.2 What ciphertext breaks (checked list)

1. Everything keyed on a name-slug: primary keys, the `group by` in the two views (`20261020000000_user_memory.sql:25-66`), `@>` provenance (`:160`), relation endpoint validation, suppression hashing. Fixed by opaque ids and by moving the logic to the device.
2. The `entities(user_id, name)` btree.
3. pgvector `<=>` and the content hash.
4. `get_entity_mentions` joins entries to turns on `ct.text = p.text` (`20261020000000_user_memory.sql:185`).
5. All in-database redaction (section 8).
6. `request_hash` as an md5 of plaintext, and replay by equality.
7. Server-side length caps in characters. They become byte caps on ciphertext: `cap_bytes = old_cap_in_characters × 4 + 61` (UTF-8 worst case plus envelope). LM-46's caps apply to those.
8. `jsonb` columns with free text: `entities.metadata`, `relations.metadata`, `notebooks.mode_context`, `session_cards.card`, `session_briefs.brief` (their JSON shapes beyond the documented examples are *(unverified)*).

---

## 7. Text jobs: every job that reads journal text

**"Device"**: runs on the phone; the server sees only ciphertext.
**"One-request handover"**: the phone sends plaintext (always with names swapped, except the one case marked) to a Lambda for a single request. The Lambda uses it in memory and forgets it. It then reaches Gemini under the paid-API terms (LM-43). Google keeps prompts for a limited, unpublished period for abuse monitoring (`docs/security/ai-processing.md` section 6, ruling R13), so **we never say "keeps nothing"**.

| Job | Runs | What the server sees, and for how long | Changes (ticket) |
|---|---|---|---|
| **Closing card** (`close-session` Lambda, `infra/lambda/close-session/core.mjs`) | One-request handover | **Lambda:** the name-swapped turns and the swapped entity list, in memory for one request. Lambda timeout 30 s, soft deadline 27 s (`infra-stack.ts:152`, `core.mjs:15`). **Gemini 2.5 Flash:** the same swapped text. **Database:** nothing. The card comes back to the phone, which encrypts and saves it. | Keep only the version-2 path (swapped text in the body; the client already sends `version: 2`, `lib/services/session_card_service.dart:182`). **Retire the version-1 path** that reads `conversation_turns` (`core.mjs:222-228`). Remove the Lambda's calls to `get_notebook_snapshot` (`:220`), `save_session_card` (`:413`) and `redact_forgotten_text` (`redact.mjs:17`). The "is there a card for this revision" check moves to the device. (LM-93) |
| **Opening brief, written** (`brief.mjs`) | One-request handover | Same as the card. | Retire version 1 (`brief.mjs:398-421` reads `conversation_turns`, `follow_ups`, `entities`, `user_entities`; `:467` saves). (LM-93) |
| **Opening brief, spoken** (`speakForApp`, `brief.mjs:297-335`) | One-request handover, **real name** | **Lambda and Gemini TTS** see the opening line **with the real name**, in memory for one request, up to 10 minutes after the token is issued (token TTL, `speak-token.mjs:14`). This is the ruling in LM-56 and it **still holds**: it is the one request that carries a real name, and the app's log tags it `briefSpeak` (`lib/services/shared_log.dart:21-23`). Audio comes back and the phone seals it. | **Open design point for LM-93:** the Lambda checks that the real line equals the written line "but for names" by reading up to 1000 entity names from the database (`brief.mjs:310-313`). It can't once names are ciphertext. Proposed: the phone sends, in the same request, the stand-in→real mapping for that line, and the Lambda checks the structure. Without a check, the endpoint is a free text-to-speech service for any text the signed-in caller sends. |
| **Graph extraction** (`extract-graph` Lambda, `core.mjs`) | One-request handover | **Lambda:** swapped turn text, swapped recent conversation, the swapped list of existing entities (`core.mjs:300-340`), in memory for one request (timeout 30 s; Gemini call 7 s, up to 3 tries). **Gemini 2.5 Flash:** the same. **DynamoDB `GraphExtractionCache`:** today it also stores the extracted *patch* (entity names, descriptions, relations, in stand-in names) plus a hash for **7 days** (`core.mjs:73-82, 402, 414, 498`; `infra-stack.ts:117-124`). | **Decided: keep the cache until Phase 3 ships, name it in copy, and remove it in the Phase 3 rollout (LM-111; section 16, item 10).** After removal, idempotency is on the device (LM-102: extraction keyed by turn id), and a retry after a crash can call Gemini again. Until removal, the 7-day patch must be named wherever the handover is described. Remove the Lambda's `redact_forgotten_text` call (`core.mjs:310-325`). (LM-94) |
| **Graph merge** (`_commit_apply_turn` chain in SQL) | Device | Ciphertext rows, ids, revisions. | Port to Dart (LM-94). |
| **Embeddings** (`embed-entities` edge function, `embed-reconcile` every 15 minutes) | Device | Encrypted vectors (section 10), or none. | Retire the function and the cron job (LM-95). `embed-orphan-prune` (every 30 minutes) works on ids only; it stays only while server vectors exist. |
| **Memory search** (`retrieve-memory` edge function) | Device | Nothing. The function today receives the user's query in plaintext (`handler.ts:37`) and reads the whole graph and quote excerpts from the database (`handler.ts:270, quotes.ts:101`). | Retire the server read path (LM-95). |
| **Forget and redaction** | Device | Encrypted forget entries and ciphertext. | The 48 functions in section 8 (LM-96). |
| **Opt-in transcript erase** | Device (the app already drives it) | A job row with a count. | `forget_erase_step` retired (LM-99). |
| **Export** (`export_my_data`) | Device | Ciphertext rows. | The phone decrypts and builds the zip (LM-97). |
| **Auto-forget** (`forget-old-transcripts`, pg_cron daily 03:15, `20261104000350_auto_forget.sql:125-126`) | Server, by date only | Timestamps. | Works unchanged on ciphertext rows (LM-98). |
| **Gemini Live voice** | Device → Google, no server hop | **Not a server job.** Google receives live audio, the system instruction (which can carry retrieved memory and the opening brief) and tool results (including real names and quotes from memory search). The broker Lambda mints a 30-minute token and never sees audio (`infra/lambda/live-session/core.mjs:33-157`). | Unchanged (section 13). |
| **Migration to encrypted** | Device | Ciphertext uploads. | LM-106. |
| **Legacy edge functions** `extract-graph` (Groq `llama-3.3-70b`) and `speak-agent` (ElevenLabs) | n/a | Not called by Flutter. `speak-agent` is called by the web app. Whether either is deployed is *(unverified)*. | Delete (LM-67). The web app is out of scope (section 15). |
| `live-session`, `supabase-authorizer`, `embed-orphan-prune`, `forget-old-transcripts` | n/a | No journal text. | Unaffected. |

**Shared hygiene that already holds** and stays: logs carry ids, counts and codes only, through an allowlist (`infra/lambda/close-session/safe-log.mjs:10-30`); 14-day log retention (`infra-stack.ts:88-91`); the Gemini key lives in Secrets Manager.

**One new guarantee only the device can give.** Today the server checks forgotten names before the model call and fails closed (`redact.mjs:19-20`, `core.mjs:402-406`). With ciphertext, the server can't. A forgotten name reaching Gemini is then prevented only by the device's own redaction and its existing swap-failure rule (`[omitted]` when a swap can't be verified, `lib/services/pseudonym_service.dart:11, 41-48`). LM-96's test that intercepts every handover payload and looks for a forgotten name is therefore a launch gate, not a nicety.

---

## 8. The SQL functions

**Count.** The research parsed all 36 migrations, resolving each function to its latest definition and following `alter … rename`. Final live functions: **79** (78 names; `forget_entity` has two overloads). **48** read plaintext names, slugs, transcript text, card or brief text, labels or descriptions, directly or through helpers; **31** do not. This differs from the "77 and 27" in LM-96, which came from a 2026-11-15 count that was not re-checked. 35 of the 48 are in the redaction, forgetting and suppression family; 13 are commit, snapshot, export, card, brief, mentions, graph and edit functions. The higher count comes from one-line helpers (`_slugify`, `_no_word_gaps`, `_slug_words`, `_slug_text`, `_map_relation_id`, `_erase_slugs`), the transcript-erase helpers added by `…forget_erase_transcripts.sql`, and three-layer commit shims. Four live functions exist only through `alter … rename` (`_commit_apply_turn_core`, `_commit_apply_turn_redacted`, `_remove_entity_core`, `_forget_entity_core`), so a grep for `create function` misses them. Dropped and gone: the 5-argument `save_session_card`, `_jsonb_redact`, `_jsonb_mentions`, `_name_pattern`, and the older overloads of `_forget_counts`, `_redact_text` and `_forget_mentions`.

**Dispositions.** **MOVE** = the logic goes to Dart on the device. **KEEP-IDS-ONLY** = stays on the server but rewritten to work on ids, ciphertext and timestamps only. **RETIRE** = deleted. Migration files are abbreviated by their timestamp suffix; `fscope` is `20261104000800_forget_scope.sql`, `fresid` is `…0900_forget_residual.sql`, `feverywhere` is `20261112100000_forget_everywhere.sql`, `ferase` is `20261112300000_forget_erase_transcripts.sql`.

### 8.1 Matching, slug and redaction primitives (22)

| Function | Final definition | Disposition |
|---|---|---|
| `_slugify(text)` | fscope:49 | MOVE. The device keeps a byte-for-byte equal rule so old forget entries still match. |
| `_no_word_gaps(text)` | fscope:60 | MOVE (script test for Thai/CJK). |
| `_slug_words(text)` | fresid:28 | MOVE (the multi-word rule). |
| `_slug_text(text)` | feverywhere:92 | RETIRE (a SQL prefilter only). |
| `_redact_inside_word(text,bytea,text[])` | fscope:69 | MOVE. |
| `_redact_text(text,bytea,text[],boolean,int)` | fresid:41 | MOVE. The core matcher: longest run, slug compare, "someone". |
| `redact_forgotten(uuid,text)` | fresid:119 | MOVE. |
| `redact_forgotten_text(text)` | fscope:209 | RETIRE. Today the Lambdas call it over HTTP (`extract-graph/core.mjs:310`, `close-session/redact.mjs:17`); the device redacts before sending. |
| `_jsonb_redact_all(uuid,jsonb)` | fresid:149 | MOVE. |
| `_jsonb_redact_forgotten(uuid,jsonb)` | fscope:230 | MOVE. Card redaction happens before the card is sealed. |
| `_json_mentions_forgotten(uuid,jsonb)` | fregen:162 | MOVE. |
| `_forget_mentions(jsonb,bytea,text[],boolean,int,text)` | fresid:177 | MOVE. |
| `_context_text(uuid,text)` | feverywhere:46 | RETIRE. |
| `_set_context_text()` (trigger function) | feverywhere:70 | RETIRE. Drop both triggers (feverywhere:83-88) and the `context_text` columns. |
| `_backfill_context_text(int)` | backfill:9 | RETIRE (one-shot). |
| `_commit_redact_entity(uuid,jsonb)` | fresid:372 | MOVE. |
| `_commit_redact_ids(uuid,jsonb)` | feverywhere:310 | MOVE. |
| `_redact_id(uuid,text,text)` | feverywhere:113 | MOVE. |
| `_map_relation_id(text,jsonb)` | feverywhere:144 | MOVE (the rename becomes moot with opaque ids; ported only for the LM-106 migration). |
| `_erase_slugs(text[])` | ferase:41 | MOVE (multi-word names only). |
| `_transcript_redact(text,text[])` | ferase:53 | MOVE. |
| `_transcript_may_name(text,text[])` | ferase:68 | RETIRE (a prefilter). |

### 8.2 Forget, suppression and erase (13)

| Function | Final definition | Disposition |
|---|---|---|
| `forget_entity(text)` | feverywhere:546 | MOVE. |
| `forget_entity(text,boolean)` | ferase:230 | MOVE. The whole flow. The device decrypts, redacts, re-encrypts, writes back with revision checks, adds a forget entry. |
| `_forget_entity_core(text)` | fresid:230 (renamed at feverywhere:544) | MOVE. |
| `forget_entity_preview(text)` | ferase:105 | MOVE. The passage count (`transcriptPassages`) is computed from the device's own decrypted data. |
| `forget_erase_sample(text,int)` | ferase:138 | MOVE. |
| `forget_erase_step(uuid,int)` | ferase:331 | RETIRE. The device rewrites rows and uploads replacement ciphertext. **Needs a new write**, "replace this row's payload with revision check", which no function provides today. |
| `_transcript_passages(uuid,text[],int)` | ferase:79 | MOVE. |
| `_forget_slugs(uuid,text)` | fscope:273 | MOVE. |
| `_forget_counts(uuid,text,text[])` | fresid:192 | MOVE. |
| `_forget_rename_ids(uuid,jsonb)` | feverywhere:202 | MOVE (moot with opaque ids). |
| `_suppression_hash(uuid,text)` | fperson:59 | RETIRE. The server-held HMAC key goes (section 12). |
| `_suppressed_ids(uuid,text[])` | fperson:72 | RETIRE. |
| `_forgotten_ids(uuid,text[])` | fscope:504 | RETIRE. |

### 8.3 Graph merge and RPCs that carry or return plaintext (13)

| Function | Final definition | Disposition |
|---|---|---|
| `_commit_apply_turn(uuid,uuid,jsonb)` (outer) | feverywhere:390 | MOVE. |
| `_commit_apply_turn_redacted(uuid,uuid,jsonb)` | fresid:395 (renamed feverywhere:388) | MOVE. |
| `_commit_apply_turn_core(uuid,uuid,jsonb)` | fperson:208 (renamed fscope:528) | MOVE. The merge: dedupe, aliases, "a user-written description wins" (`description_source`). |
| `_commit_check_caps(jsonb)` | caps:42 | KEEP-IDS-ONLY. Becomes a byte cap on the envelope. |
| `commit_notebook(uuid,bigint,uuid,jsonb)` | fscope:605 | KEEP-IDS-ONLY. Revision check, idempotency ledger, lock, revision bump. Accepts ciphertext rows. Callers: `lib/services/notebook_commit_service.dart:31`, and `src/lib/notebook-commit.ts:87` (web, out of scope). |
| `get_notebook_snapshot(uuid)` | feverywhere:683 | KEEP-IDS-ONLY. Returns ciphertext plus ids, revision, timestamps. Its Lambda caller goes. |
| `get_entity_mentions(text,int,timestamptz)` | feverywhere:633 | RETIRE. Device searches its own entries. |
| `get_user_graph(text[],int)` | usermem:84 | RETIRE, with the two views. |
| `edit_entity_description(text,text)` | memctl:62 | MOVE. The edit happens in the device graph and is stored through the commit path. |
| `save_session_card(uuid,bigint,jsonb,text,text,boolean)` | reconcile:29 | KEEP-IDS-ONLY. Store ciphertext, check `source_revision` and `conversation_mode`. Title/summary extraction and redaction move to the device. |
| `save_session_brief(uuid,bigint,jsonb,text,int)` | nobrief:12 | KEEP-IDS-ONLY. Store ciphertext plus sealed audio. |
| `get_session_brief()` | briefs:145 | KEEP-IDS-ONLY. The "returning" flag uses counts and the plaintext `speaker` column. |
| `export_my_data(uuid[])` | export:23 | KEEP-IDS-ONLY. Returns ciphertext rows. |

### 8.4 The 31 that read no text

| Function | Disposition |
|---|---|
| `forget_old_transcripts(int)` (cron `forget-old-transcripts`, autoforget:125; deletes by `created_at`) | **KEEP**, unchanged |
| `set_transcript_retention`, `mark_transcript_retention_offered`, `mark_privacy_screen_seen`, `list_my_sessions`, `revoke_my_session`, `handle_new_user` (copies `display_name`: a plaintext name the server still sees) | KEEP |
| `delete_notebook`, `delete_empty_notebook`, `mark_session_brief_played`, `purge_deleted_user_rate_limits` | KEEP |
| `remove_entity(text)`, `_remove_entity_core`, `_drop_entity_rows` | KEEP-IDS-ONLY: delete rows by opaque id. The suppression-hash insert inside goes. |
| `_commit_clear_notebook(uuid)` | KEEP (minus the embeddings delete if vectors go) |
| `_revisions(uuid)` | KEEP if any server forget path remains, else unused |
| `forgotten_marker()` | KEEP, **re-pointed** at `forget_entries` (count and newest `created_at`). Today it reads `entity_suppressions`, which is retired. |
| `bump_retrieve_rate`, `match_entity_embeddings`, `match_user_entity_embeddings` | RETIRE with `retrieve-memory` (the vector functions because search moves to the device) |
| `_keep_cards_current`, `_map_ids`, `_commit_answer_follow_up`, `_suppression_key` | RETIRE |
| `_erase_remaining`, `forget_erase_pending` | RETIRE with the erase-jobs table (the device keeps its own cursor) |
| `enqueue_embed_entities`, `embed_reconcile_sweep`, `embed_orphan_prune`, `_enqueue_embed` | RETIRE (cron `embed-reconcile` unscheduled, `embed-orphan-prune` unscheduled once server vectors go) |
| `conversation_runtime(text,jsonb)` | RETIRE (dead per `docs/security/admin-access.md:45`; unverified outside the repo) |

**pg_cron after Phase 3.** Only `forget-old-transcripts` remains.

**Needs a decision before the rewrite (and is in section 6).** Ids and relation ids spell names today (`_map_relation_id`, `feverywhere:144-157`). KEEP-IDS-ONLY is honest only once ids are opaque, and the old HMAC hashes (which hash slugs of names) can't be reused.

---

## 9. Failure and delay model

With keys only on the phone, the server cannot finish text work while the phone is away. **Design for delay, not loss.** (Details: LM-102 to LM-104.)

- **Every step is safe to repeat.** Keys: commit by `(notebook_id, request_id)` with a hash of the ciphertext; card and brief by notebook and revision; extraction by turn id; vectors by entity id and content hash (the hash inside the ciphertext); erase batches by job and batch.
- **Retries replay stored ciphertext** (section 2.2).
- **The phone catches up** on launch and on resume, after unlock, open notebook first, without blocking a session (LM-103). Facts today: turns replay only when that notebook is opened (`_restoreTurnsForNotebook`, `lib/providers/journal_provider.dart` near line 1341), the card retries only inside the close call, nothing sweeps every notebook at launch, and there is no background work on iOS (no `BGTaskScheduler`, no `UIBackgroundModes`).
- **Background tasks (LM-104) are a bonus, never a promise.** What Apple documents: processing tasks "can run for minutes", can be interrupted and run only when the device is idle (BGProcessingTask documentation). Apple's pages give no number for `BGAppRefreshTask` or `beginBackgroundTask` *(the commonly cited ~30 seconds is from secondary sources, unverified)*. Apple does not clearly state what happens after a force quit; forum reports conflict *(unverified)*. So: do not rely on background completion after a force quit, and write no copy that promises it.
- **Key access in the background:** `afterFirstUnlock` items are readable in background tasks once the phone has been unlocked since restart (Apple recommends the class for background updates; forum reports of -25308 before first unlock). A job that hits -25308 waits. It does not fail the item.
- **Rollback detection.** The device remembers the highest revision it has seen per notebook and warns if the server reports a lower one.
- **Lost phone before its turns were uploaded.** Turns only in the lost phone's local journal are lost; a second phone, after the user types the recovery phrase on it, can finish server-side steps that need only ciphertext (LM-103 case 5). The copy says so.
- **No keys, nothing to retry for.** If no phone still holds the key and the phrase is lost, the journal is unrecoverable. With no iCloud sync, one lost phone and no phrase is enough. That is the decided cost of no escrow.

---

## 10. Search and embeddings

- Search runs on the device: brute-force cosine over decrypted vectors (a 384-dimension model, gte-small).
- **Recommended:** the encrypted vectors are stored on the server (section 6), so a new phone or a reinstall does not have to re-embed the whole graph. The staleness hash is inside the ciphertext.
- **Alternative:** vectors kept only locally and rebuilt per device. Simpler server, but a full re-embed on every new phone, with battery cost.
- **Not measured, and the decision waits on it (LM-95 step 1):** gte-small's size and load time on the device, time to embed one entity, brute-force search time over the largest current graph, battery cost of a full re-embed, all on the oldest supported iPhone. If the numbers are unacceptable the ticket stops and returns to the user.
- **What lags:** after a new entity, its vector is built at the next catch-up; search may miss that entity until then, silently (LM-103 case 4).
- **Live voice memory.** Live's `retrieve_memory` tool already returns real entity names and quotes to Gemini (`lib/providers/journal_provider.dart:1287-1320`). Moving search to the device does not change what Google receives (section 13).

---

## 11. What the server can still see, in plain words

**What stays hidden from the database and from us** (once an account has migrated and the plaintext is gone): what you say, what Lumen writes about it, the names of people, places and projects, how they relate, the titles and summaries of your sessions, your cards and briefs, the opening line's audio, and what you forgot. The server sees these only as scrambled bytes it has no key for.

**What the server can still see:**

- **That you have an account**, your sign-in identity, and, unless we decide otherwise, the display name you gave (`profiles.display_name`).
- **When you use the app:** the time of every turn (`spoken_at`, `created_at`), when a session started, and when it was last updated. Which days you write, and roughly when in the day.
- **How much:** the number of notebooks, the number of entries and turns in each, the number of entities and relations (one row each), and the size of each row. There is no padding (section 2.5), so sizes are exact.
- **How often you change things:** each notebook's revision counter goes up with every commit and edit, so the server sees how many edits a notebook has had and in what order.
- **Who spoke:** whether a turn was the user or the assistant, and whether it was typed or spoken.
- **The kind of session:** one of five conversation modes (until that moves into the ciphertext).
- **Your settings:** the auto-forget period (90, 30 or 7 days), when you were offered it, when you saw the privacy screen, and whether a brief was played and when.
- **That you forgot something, and when:** the number of forget entries and each one's date. Not the name.
- **That a session had its transcript auto-forgotten**, and when.
- **Which keys exist:** how many notebook keys, their versions, when they were created, and the recovery key-derivation settings. Not the keys.
- **Network facts:** IP addresses, device names (`list_my_sessions` exposes the user agent), the time of every call, and the time and size of every call to our AWS Lambdas, which includes the moment a card or brief is generated.
- **A bad server can still:** delete rows, refuse to serve them, or hand back an older valid version of a row. It cannot read a row, edit a row without the change being detected, or move a row to a different place without the tag check failing.

**What other parties see (this does not change):**

- **During a handover request** (card, brief, extraction): our Lambda and Google's Gemini see the text with names swapped for stand-ins, for the length of that request. Google may keep it for a limited, unpublished period.
- **The spoken brief opener:** the Lambda and Google's text-to-speech see the opening line with the **real name** (decision LM-56). It is the one request that carries a real name.
- **Live voice:** Google receives your live audio and the system instruction, and the memory the app fetches during the talk, **with real names**. Phase 3 encrypts what is *stored*; it does not change this.
- **While a plaintext backup exists:** the pre-deploy backup (LM-105 part 1) and Supabase's own backups hold every un-migrated user's journal in plaintext until they age out. (Decided 2026-12-12: not waited for, as the data is mock; see the decisions log.)

---

## 12. Forget under encryption (LM-85, LM-86)

**Rule (decided): a forgotten name is blocked forever, and Forget always erases the name from the user's own transcripts.**

- **The block list:** one encrypted forget entry per person, under SK (section 6). On unlock the device decrypts the list into memory and keeps a set of normalized slugs. Every turn is checked on the device before it is stored, before it is swapped and sent to any model, and before a card or brief is shown. LM-96 step 2 measures this check for the largest realistic list; for realistic list sizes the lookup is a set membership test.
- **A new person with the same name** (a new colleague called Maya Chen) can never be remembered without an "unforget". That is the decided cost. An "unforget" control may come later.
- **Cross-device:** a second phone learns of a forget by the `forgotten_marker` (count and newest date, plaintext) changing, then downloads and decrypts the list. Same as today's marker, now backed by `forget_entries`.
- **Migration from the Phase 2 hashes (open point for LM-105).** Existing entries are keyed hashes under a *server-held* per-user key (`suppression_keys`, `…forget_person.sql:35,59-66`). The device can't turn a hash back into a name. To match hashes against names it already knows, it needs that key. Proposal (**not taken**): a one-time fetch of the user's own hash key into the device, then the server deletes the key. **Decided 2026-12-12: the server keeps its hash key and the old hashes.** The server can therefore still test guessed names against old forgotten-name hashes. New forgets are stored encrypted (LM-92 `forget_entries`). Copy must not claim "we can't read it" without disclosing this, or this decision must be revisited before the claim ships.

### 12.1 Open points from LM-86

**Placeholder or removal?** Today a forgotten multi-word name is replaced by a neutral word, "someone" (`_redact_text`, `fresid:41`).

- **Recommendation: keep the placeholder.** It is what ships, it is checkable, and it changes only the name. Removing the sentence or clause needs sentence and clause detection across languages, can delete unrelated words the user said, and cannot be undone (no server copy, no escrow).
- **"No sign or trace" cannot be literal.** Pronouns ("she"), descriptions ("my sister who lives in Leeds") and the shape of a sentence remain; only the name goes. The Forget screen must say that, in these words or close: "We'll replace the name with 'someone' everywhere it appears in what you said, and Lumen will never bring it up again. We can't change the rest of a sentence. You can't undo this." Plus the passage count from the preview. **Needs the user's approval**, because it falls short of the wording in LM-86.

**Single-word names** ("Will", "May") are **not** erased from transcripts (ruling R34): ordinary words would be rewritten. For them:

- The name is still blocked going forward, and removed from the graph, cards and briefs by name match.
- The transcripts keep the word. The Forget screen must say so, with the count: "'Will' appears N times in your saved transcripts. We didn't change them, because it's also an ordinary word."
- *(Unverified: whether card and brief redaction by name also skips single words today; check `_redact_text` before LM-96.)*

**What remains after a Forget:** the encrypted forget entry itself, readable only with the user's key, plus its date and the count of entries (section 11).

---

## 13. Gemini Live voice path (LM-101)

Phase 3 encrypts storage. It does **not** change the Live voice path, and pseudonymization does not apply to it.

- Live sends the user's microphone audio, the system instruction (which can carry retrieved memory and the opening brief), and tool results (including real entity names and quotes from memory search) from the phone directly to Google over a WebSocket, using a 30-minute single-use token from our broker (`lib/services/gemini_live_client.dart:130-135`, `infra/lambda/live-session/core.mjs:33`). The model is `gemini-3.1-flash-live-preview` (`infra-stack.ts:112`). Session resumption is on.
- No swap is applied there (no `PseudonymService` call in the Live path: `lib/providers/supabase_provider.dart:81, 101, 139` wire it only to extraction, card and brief). *(High confidence; the research flagged the tool-result path near `journal_provider.dart:1874` for one more check before the sentence goes into copy.)*
- So the "Who hears you" screen, the security page and every Phase 3 claim must say Live sees real names and audio. `test/privacy_copy_test.dart` asserts the Live line is present wherever storage encryption is claimed (LM-101, LM-110).

---

## 14. Copy rules

Copy follows shipping (LM-110).

- **Never** "keeps nothing" (ruling R13).
- **Never** "we can't read your journal" before it is true for that account: migration complete (LM-106) **and** the audit closed (LM-109).
- **"Only your devices and your recovery phrase"** is the wording for who can open the journal (replacing "a key only your devices hold"), and only for a migrated account. It must match section 4.2: the key is on the user's iPhones and in their phrase, not in iCloud.
- **The recovery-phrase loss warning is shown always, from setup (LM-91), and is stronger than the first draft.** It must say that every new or replacement iPhone needs the phrase, that Lumen can't add a phone without it, and that losing all iPhones without the phrase loses the journal for good. Draft for sign-off: "To use your journal on a new iPhone, you'll need your 12-word recovery phrase. If you lose all your iPhones and this phrase, your journal is gone for good. We can't get it back, because we never have your key."
- The security page states that the key is not in iCloud Keychain and not in iPhone backups.
- The handover line says what is sent: "To write your card, Lumen sends a version with names swapped out to our server for that one request. It isn't stored." (LM-110 draft.) It does not say Google keeps nothing.
- The spoken-brief line says the opener is spoken with the real name.
- The Forget screen follows section 12.1.
- The export line must not say "deleted immediately" (the zip can linger up to an hour).

---

## 15. Out of scope

- **The web app** (`src/`, TanStack Start). Encrypted journals can't be read in a browser. See LM-112: the web app makes no claim about encrypted storage, and shows "This journal is locked to your iPhone." for a migrated account. This is the one web change Phase 3 implies; it is not ticketed for build. **Decided 2026-12-12: nothing for now.** A locked account may show errors or blank pages in the web app; revisit before any real user can reach it. The web app also calls `commit_notebook` and `get_notebook_snapshot` (`src/lib/notebook-commit.ts:87,103`), so it keeps working only for accounts that have not migrated.
- Confidential inference (option D in the privacy design); replacing Gemini Live; the name parser (LM-87); an "unforget" control; a persistent decrypted cache; Android or web devices; remote wipe. (Phone-to-phone key transfer, LM-89 option C, is now in release 1: section 4.5.)

---

## 16. For the user to approve

1. **DECIDED: option B.** The Secure Enclave wraps each phone's copy of the master key (a P-256 Enclave key wraps the AES master key by ECIES, since the Enclave can't hold an AES key); Keychain items are `ThisDeviceOnly` (`afterFirstUnlockThisDeviceOnly`); there is no iCloud Keychain sync; a second or replacement iPhone gets access only by typing the recovery phrase (4.1 to 4.3, LM-89 option B). **Decided by the user, typed directly, 2026-11-16**, reason: "our target audience is entrepreneurs and professionals who value their privacy and a phrase would be minimal effort". This reverses the earlier iCloud-sync answer (an earlier relayed approval of the sync version, commit `6f088cd`, is superseded). Cost, stated plainly: no Face ID per use, so code running as Lumen on an unlocked-once phone can use the key; every new phone needs the phrase. Whether the Secure Enclave key can be used while the phone is locked after first unlock is *(unverified: test on a real phone in LM-90 and LM-104)*.
2. **Library (accepted, relayed from another session, 2026-12-13; not typed in this session):** `cryptography` 2.9.0 + `cryptography_flutter` 2.3.4 (AES-256-GCM in CryptoKit; HKDF and Argon2id pure Dart and unaudited), versus a Flutter upgrade to use libsodium (2017-audited C library, XChaCha20-Poly1305, native Argon2id).
3. **12-word phrase (accepted, relayed); Argon2id 64 MiB / t=3 / p=1**, falling back to 19 MiB / t=2 if LM-90's benchmark says so. The BIP-39 word list is used, the BIP-39 seed is not. The memory setting waits on the oldest-iPhone benchmark.
4. **DECIDED 2026-12-12: one key with random nonces**, no per-record subkeys (against the recommendation). See 2.2.
5. **DECIDED 2026-12-12: yes, hide ids and relation endpoints inside the ciphertext.** Existing rows are re-keyed during migration.
6. **DECIDED 2026-12-12: no padding**; exact sizes (against the recommendation).
7. **DECIDED 2026-12-12: yes.** Turn journal sealed under UK, class `completeUntilFirstUserAuthentication`, excluded from backup.
8. **DECIDED 2026-12-12: yes.** Phrase entropy kept inside the Secure-Enclave-wrapped blob so "Show my recovery phrase" works behind Face ID. A lost phone then holds the old phrase, so a revocation also changes the phrase.
9. **Encrypted vectors on the server** (recommended) versus local-only; waits on LM-95's measurements.
10. **DECIDED (user, typed in a fork of the parent session, 2026-11-16: "keep the extraction cache until phase 3 is in place"):** keep the 7-day DynamoDB extraction cache as it is until Phase 3 ships, and name it in copy (as the delete dialog already does). Remove it as part of the Phase 3 rollout (LM-111), when extraction idempotency moves to the device (LM-102). *(Recorded from a message relayed by another Claude session.)*
11. **Forget placeholder:** keep "someone" (recommended) versus removing sentences; and the Forget-screen wording that admits "no trace" is only the name (12.1).
12. **DECIDED 2026-12-12: yes.** `profiles.display_name` and `notebooks.conversation_mode` stay plaintext in the first release.
13. **DECIDED 2026-12-12: no handover.** The server keeps its hash key and the old hashes (12), against the recommendation. The server can test guessed names against old hashes; copy must say so or the decision must be revisited before the claim ships.
14. **DECIDED 2026-12-12: keep, and state it in the privacy text.** The spoken brief still carries a real name to the TTS request (LM-56), with the verification redesign in section 7.
15. **DECIDED 2026-12-12: yes, keep the key.** The wrapped blob and device key survive an app reinstall on the same phone and are matched to the account. Wiping would force the phrase after every reinstall.
16. **Revocation needs a new phrase on each remaining phone.** Phone-to-phone transfer now exists in release 1 (4.5); whether it can carry the new phrase is for its security review. Until then, retype.

---

## 17. Unverified, and where it gets checked

| Claim | Checked in |
|---|---|
| Secure Enclave key accepts `AfterFirstUnlockThisDeviceOnly` with `.privateKeyUsage` alone, and works from a locked-phone background task | LM-90 and LM-104, real iPhone |
| ECIES algorithm `eciesEncryptionCofactorVariableIVX963SHA256AESGCM` with Secure Enclave keys | LM-90, real iPhone |
| The wrapped blob and device key survive an app reinstall; they are absent after a restore onto a new phone or a device-to-device transfer | LM-90, real iPhones |
| The iOS Simulator has no Secure Enclave | LM-90 |
| Pure-Dart Argon2id time and memory on the oldest iPhone | LM-90 step 1 |
| Secure Enclave is P-256 only (Apple developer page not fetched directly) | read the page before copy mentions it |
| NIST SP 800-38D 2^32 random-nonce limit | design avoids relying on it |
| Background task limits, force-quit behaviour, -25308 cases | LM-104 step 1, on a device |
| Supabase session storage class, and whether it's readable while locked | LM-104 |
| Whether the device backup is Apple-readable for this user (needs ADP) | before backup claims |
| `conversation_turns.turn_id` generation; `notebooks.ended_at` server reads; JSON shapes of metadata columns | LM-92 |
| Whether `entity_suppressions` can't be recovered into names beyond the plan in section 12 | LM-105 |
| Supabase platform backup retention | LM-105 part 1 |
| Edge function wall-clock limits; whether the Groq and ElevenLabs functions are deployed | LM-67 |
| `pubspec.lock` is stale (omits `flutter_secure_storage`, `local_auth`, `passkeys`); resolved versions unknown until `flutter pub get` | LM-90; never commit the lock |
| Live tool-result path pseudonymization (`journal_provider.dart` near 1874) | LM-101 |
| Whether single-word names are skipped in card/brief redaction | LM-96 step 1 |

---

## 18. Ticket map

| Section | Tickets |
|---|---|
| 2, 3, 4 | LM-90, LM-91, LM-107 |
| 5, 6 | LM-92, LM-100, LM-105, LM-106 |
| 7 | LM-93 to LM-99 |
| 8 | LM-96 (step 1 is this table) |
| 9 | LM-102, LM-103, LM-104 |
| 10 | LM-95 |
| 11, 13, 14 | LM-101, LM-110 |
| 12 | LM-96, LM-99, LM-105 |
| Proof | LM-108, LM-109 |
| Rollout | LM-111 (schema additive first; no real users yet, so the old unlocked way is switched off when Phase 3 ships rather than kept per account) |

## Sources

- Apple Platform Security, "Keychain data protection": https://support.apple.com/guide/security/keychain-data-protection-secb0694df1a/web
- Apple Platform Security, "Data protection classes": https://support.apple.com/guide/security/data-protection-classes-secb010e978a/web
- Apple Platform Security, "Secure Enclave": https://support.apple.com/guide/security/secure-enclave-sec59b0b31ff/web
- Apple developer, "Protecting keys with the Secure Enclave": https://developer.apple.com/documentation/security/protecting-keys-with-the-secure-enclave
- Apple developer, `BGProcessingTask`: https://developer.apple.com/documentation/backgroundtasks/bgprocessingtask
- RFC 9106 (Argon2), section 4: https://www.rfc-editor.org/rfc/rfc9106.html#section-4
- OWASP Password Storage Cheat Sheet: https://cheatsheetseries.owasp.org/cheatsheets/Password_Storage_Cheat_Sheet.html
- BIP-39: https://github.com/bitcoin/bips/blob/master/bip-0039.mediawiki
- NIST SP 800-38D: https://csrc.nist.gov/pubs/sp/800/38/d/final
- `cryptography` and `cryptography_flutter`: https://pub.dev/packages/cryptography, https://pub.dev/packages/cryptography_flutter (iOS plugin source: https://github.com/dint-dev/cryptography)
- `flutter_secure_storage` options source: https://github.com/juliansteenbakker/flutter_secure_storage
- libsodium audit: https://www.privateinternetaccess.com/blog/2017/08/libsodium-audit-results/
