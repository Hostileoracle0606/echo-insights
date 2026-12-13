# LM-90 results: key management module

**Date:** 2026-12-12 · **Branch:** `phase3/lm-90-key-management` · **Ticket:** LM-90 in `docs/phase3-device-keys-tickets.md` · **Spec:** `docs/superpowers/specs/2026-11-16-zero-access-journal-design.md` sections 2 to 5.

## Status in one table

| Item | Status |
|---|---|
| Dart module `lib/crypto/` with interface, real implementation and fake | Built, unit-tested on the host |
| Swift Secure Enclave vault `ios/Runner/DeviceKeyVaultCore.swift`, `KeyVaultChannel.swift` | Built and compiled for the iOS Simulator. **Never run against a Secure Enclave.** |
| Step 1 benchmark, host (Apple M4, macOS) | Measured (below) |
| Step 1 benchmark, **oldest supported iPhone** | **NOT MEASURED** |
| Device check (a): locked phone, background task unwraps | **NOT VERIFIED** |
| Device check (b): after reboot, before first unlock, unwrap fails | **NOT VERIFIED** |
| Device check (c): after one unlock, unwrap succeeds | **NOT VERIFIED** |
| Spec section 17 items on the Secure Enclave (class plus `.privateKeyUsage` accepted, ECIES algorithm accepted, reinstall behaviour, Simulator has none) | **NOT VERIFIED** on a device |
| Independent audit of the Dart Argon2id and HKDF | Not done (LM-109) |

Nothing on this page claims a real-iPhone result. The oldest supported iPhone is the oldest one that runs the app's iOS 16 deployment target (`ios/Runner.xcodeproj`, `IPHONEOS_DEPLOYMENT_TARGET = 16.0`): the iPhone 8 and X class (A11, 2 to 3 GB of memory). That is my reading of the target, not a measurement.

## Step 1: measurements on the host

Machine: Apple M4, macOS 26.4, Dart 3.11.5. Command: `dart run tool/crypto_benchmark.dart ...` (JIT, `dart run`). The Argon2id here is the pure-Dart implementation from `cryptography` 2.9.0, the same code the phone runs. Each KDF configuration ran 5 times in its own process.

| Argon2id (p=1, 32-byte output) | Runs (ms) | Median | Peak resident memory |
|---|---|---|---|
| 64 MiB, t=3 (spec default) | 707, 709, 711, 720, 824 | **711 ms** | 347.5 MiB peak vs 245.1 MiB at start: about **+102 MiB** |
| 19 MiB, t=2 (spec fallback) | 128, 130, 130, 135, 218 | **130 ms** | 263.3 MiB peak vs 245.2 MiB at start: about **+18 MiB** |

The 245 MiB starting figure is the `dart run` process itself, so only the difference means anything.

**Record encryption, an assumed notebook shape.** I did not read any real data, so the shape is counts I chose, bounded by the schema's size caps (spec section 6): 300 turns of 300 bytes, 60 entries of 1,200 bytes, 200 entities of 400 bytes, 300 relations of 150 bytes, one card of 24 KiB. That is 861 rows, 304 KiB of plaintext, 342 KiB sealed (45 bytes of overhead per row, no padding).

| Operation | Whole notebook | Per row |
|---|---|---|
| Encrypt (AES-256-GCM directly under the key, random nonce) | 234 ms (one run, 2026-12-12, after the revision) | 0.27 ms |
| Decrypt | 77 ms (one run) | 0.09 ms |

The encrypt and decrypt rows were re-run once after the layout change (single run, so noisy; the earlier per-record-HKDF numbers were 209 to 210 ms and 86 to 89 ms). The Argon2id rows above are unaffected.

Peak memory for this run was within the noise of the process baseline (it is dominated by the 861 held ciphertexts, about a third of a MiB).

**Caveats, plainly.**
- AES-GCM on the host is the pure-Dart implementation. On an iPhone `cryptography_flutter` runs it in CryptoKit, which is faster, so the AES part here is an upper bound, not a measure of the shipped path. HKDF is pure Dart on both.
- The M4 is far faster than an A11. **I did not measure any iPhone, and I cannot extrapolate a number from these.** The spec's target is about 0.5 to 1.5 seconds on the oldest phone (2.6).
- Release (AOT) Dart on a phone will differ from JIT on a Mac.
- A peak of about 100 MiB for Argon2id at 64 MiB is two to three times the nominal memory cost, because the pure-Dart code holds the block array as Dart objects. Whether the oldest iPhone's memory limit tolerates that is unknown (spec 2.6 already lists the jetsam limit as unverified).

**Decision rule (spec 2.6, unchanged).** `DefaultKeyManager` defaults to 64 MiB, t=3, p=1. Switch to 19 MiB / t=2 only if the oldest-phone run of probe button 9 (below) misses about 1.5 seconds or the app is killed. The switch is two constructor arguments (`newAccountKdfMemoryKiB`, `newAccountKdfIterations`); old bundles keep working because the parameters are stored with the bundle, and `KdfPolicy.production` accepts anything from 19 MiB to 256 MiB.

## Revision 2026-12-12: no padding, no per-record subkeys

Two user decisions (decisions log rows 1 and 6) changed the module:

1. **No padding.** The server may see the exact size of every record. The 256-byte padding and the 4-byte length frame are removed; the plaintext is sealed as-is.
2. **No per-record subkeys.** Each record is sealed directly under its notebook, suppression or user-data key with AES-256-GCM and a fresh random 96-bit nonce. The per-record HKDF and the 16-byte `record_salt` are removed. HKDF is still used for deriving the purpose keys (wrap, check, user-data) and the recovery wrap key from the Argon2id output.

**Envelope layout (version stays 1; nothing has shipped):**

| Bytes | Field |
|---|---|
| 0 | format version = 1 |
| 1 to 16 | key_id (uuid bytes) |
| 17 to 28 | nonce (12 random bytes) |
| 29 to n-17 | ciphertext (exactly the plaintext length) |
| last 16 | GCM tag |

Header 29 bytes, minimum envelope 45 bytes (empty plaintext allowed), overhead 45 bytes for every record. The associated data is unchanged (user_id, notebook_id, table, row_id, field_set, key_id, envelope version; length-prefixed; all-zero key id for the master-key wrap and check ciphertext). A test-only vector is in `test/crypto/fixtures/envelope_vector.json`.

### Nonce limit

AES-GCM with random 96-bit nonces under one key should not exceed 2^32 encryptions per key (NIST SP 800-38D; from memory, unverified). A journal will not realistically reach that, and key rotation (LM-107) starts a new key and resets the count. The design should state this limit, and a notebook key that is never rotated is the one to watch.

## What was built

All of `lib/crypto/` carries a licence-header comment ("to be chosen when this folder is open-sourced (LM-108)"), imports nothing from the rest of the app (a test enforces it), and is reached only through `lib/crypto/lumen_crypto.dart`.

| File | Role |
|---|---|
| `lib/crypto/lumen_crypto.dart` | The public door. |
| `src/key_manager.dart` | The `KeyManager` interface. No method returns key bytes. |
| `src/default_key_manager.dart` | The real logic over a `DeviceKeyVault`. |
| `src/fake_key_manager.dart` | `FakeKeyManager`: the real logic over an in-memory vault with a tiny KDF. For tests only. |
| `src/device_key_vault.dart` | `DeviceKeyVault` interface, `SecureEnclaveDeviceKeyVault` (method channel) and `InMemoryDeviceKeyVault` (fake that can simulate before-first-unlock and a lost wrapping key). |
| `src/record_cipher.dart` | Envelope (spec 2.3, revised below), associated data (2.4), AES-GCM key wrapping. No padding and no per-record subkeys (see the next section). |
| `src/recovery_phrase.dart`, `src/bip39_wordlist.dart` | 12-word phrase over the BIP-39 English list (checksum only, no BIP-39 seed). |
| `src/recovery_kdf.dart` | Argon2id plus HKDF (`lumen/v1/recovery-wrap`), run in an isolate; `KdfPolicy` bounds on stored parameters. |
| `src/errors.dart`, `src/bytes.dart`, `src/types.dart` | Fixed-text errors; byte helpers; value types. |
| `ios/Runner/DeviceKeyVaultCore.swift` | Secure Enclave P-256 key (tag `lumen.key.device.v1`, access control `.privateKeyUsage` only, `AfterFirstUnlockThisDeviceOnly`), ECIES wrap, Keychain blob (service `lumen.key.device.v1`, account = user id, `AfterFirstUnlockThisDeviceOnly`, `kSecAttrSynchronizable` false). |
| `ios/Runner/KeyVaultChannel.swift` | Channel `lumen/key_vault`, plus a DEBUG-only locked-phone probe. Registered in `AppDelegate.swift`. |
| `tool/crypto_benchmark.dart`, `tool/key_vault_probe_app.dart` | Step 1 benchmark; the device probe app for the checklist below. |

Not wired into any existing screen or service. Nothing calls the module yet.

## Host test results

See the commit message and the final report for the exact counts. Tests live in `test/crypto/`: known-answer tests (RFC 5869 HKDF case 1, RFC 9106 Argon2id vector, BIP-39 vectors, the BIP-39 word list's SHA-256), round trip, wrong key, tampered ciphertext at every region, changed associated data per field, the phrase restoring the same keys on a second fake phone, wrong phrase, hostile KDF parameters, before-first-unlock and lost-key handling, platform-error mapping, and scans that no logging call exists in the module and that no error text carries phrase words, plaintext or key bytes.

## Device test checklist (real iPhone, NOT VERIFIED)

Required: a real iPhone running iOS 16 or later (ideally the oldest one you own), a Mac with Xcode, a USB cable. The Simulator cannot do any of this: it has no Secure Enclave, and the vault says so (`no_secure_enclave`).

Safety: the probe uses the throw-away account id `lumen-probe` and its own Secure Enclave key tag (`lumen.key.device.v1`, the same tag the real app will use). It does **not** touch Lumen account data. But because the tag is shared, run step 0 below before any real-account work on that phone, and use button 8 to remove the probe key when you finish.

### Setup

0. Delete any earlier Lumen build from the phone. On a phone that already holds a real Lumen key, use a spare phone instead: button 8 deletes the device key.
1. `cd` to the worktree and run `flutter run -t tool/key_vault_probe_app.dart -d <iPhone name>` (debug build; the locked-phone probe is DEBUG-only). Trust the developer profile on the phone if asked.
2. In the app, tap button 1. Expect `available: true`. If it says `false`, stop: this is a Simulator or an unsupported device.

### 0. Spec section 17 items

| Step | Do | Expect | Record |
|---|---|---|---|
| S1 | Button 2 (Create keys + store blob). | `created in N ms`, no error. This proves the Secure Enclave accepted `.privateKeyUsage` alone with `AfterFirstUnlockThisDeviceOnly`, and that the ECIES algorithm `eciesEncryptionCofactorVariableIVX963SHA256AESGCM` works for encrypt (the public half). | Pass or fail; the failure code printed (an OSStatus number is the useful part). |
| S2 | Button 3 (Lock memory, unlock via Secure Enclave). | `unlock=true in N ms`. This proves ECIES decrypt inside the Secure Enclave. | Pass or fail, ms. |
| S3 | Button 4 (round trip). | `round trip ok: true`. | Pass or fail. |
| S4 | Button 9 (Argon2id timing). Do this in a **profile or release** build too: `flutter run --profile -t tool/key_vault_probe_app.dart -d <iPhone>` (the locked-phone probe will report `notImplemented` there; ignore it). | Two lines, `64 MiB t=3` and `19 MiB t=2`, with ms. Target about 500 to 1500 ms for 64 MiB. Watch Xcode's memory gauge for a kill (jetsam). | The ms for both, the iPhone model, whether the app was killed. **This is the step-1 oldest-iPhone number.** |

### (a) Locked phone, background task unwraps

1. Debug build running (as above). Button 2, then button 3 once to confirm unwrap works in the foreground.
2. Button 5 (Arm locked probe, 20 s).
3. Immediately press the side button to lock the phone. Leave it locked for about 45 seconds. (The native probe holds a `beginBackgroundTask`, so iOS gives it roughly 30 seconds of background time; the probe fires at 20 seconds, while the phone is locked.)
4. Unlock the phone, return to the app, tap button 6 (Read probe results).
5. Expect one line like `2026-... unwrapped app=background`. That means a locked-phone background execution unwrapped the Secure Enclave blob.
6. Record the exact line. Repeat 3 times, and once with the phone locked for a few minutes before the timer is armed to fire (raise `delaySeconds` in `tool/key_vault_probe_app.dart` if needed: it is the `20.0` in button 5).
   - `locked(-25308)`: the unwrap failed while locked. Then per the ticket: text jobs wait until the next unlock and no copy promises background completion.
   - `expired-before-run`: iOS ended the background time first; shorten the delay and repeat.
   - `status(-xxxx)`: record the number.

### (b) After a reboot, before the first unlock, unwrap fails (expected)

This is the one a debug session cannot do by itself: after a restart the phone is locked, and the app cannot start itself. Two ways:

1. **Needs LM-104's background task** (the intended way): once LM-104 adds a `BGAppRefreshTask`, reboot the phone, do not unlock, wait for the system to launch the task (can take hours), then unlock and read the recorded outcome. Expect `locked(-25308)`.
2. **Interim, no background launch:** this cannot be forced without a debugger-attached unlocked phone, so it stays NOT VERIFIED until LM-104. Do not substitute the Keychain's documented behaviour as a result.

Record which route was used and the outcome. If no background launch was possible, write "not verified".

### (c) After one unlock, unwrap succeeds

1. After the reboot in (b) and the first unlock, open the app (or wait for the LM-104 task) and tap button 7 (Unwrap now).
2. Expect `unwrap ok (53 bytes)`.
3. Lock the phone again and rerun (a). Expect `unwrapped app=background`.

### Reinstall and restore behaviour (spec 4.1, section 17)

1. Button 2, then delete the app from the phone, reinstall with the same `flutter run` command, tap button 7. Expect `unwrap ok (53 bytes)`: the device key and blob survive a reinstall. If it says no blob, record that.
2. Back up the phone to a Mac or iCloud, restore onto another phone (or the same phone after erasing it), run the probe, tap button 7. Expect `unwrap: no blob`: the `ThisDeviceOnly` blob must not travel. **Only do this with a spare phone**, and record "not done" if you skip it.

### Cleanup

Tap button 8 on each phone used. It deletes the probe blob and the Secure Enclave key with tag `lumen.key.device.v1`.

### Result template (fill in)

| Check | Phone model and iOS | Result | Raw outcome lines |
|---|---|---|---|
| S1 to S3 | | | |
| S4 timings | | | |
| (a) locked, background | | | |
| (b) before first unlock | | | |
| (c) after unlock | | | |
| Reinstall keeps blob | | | |
| Restore to new phone has no blob | | | |

## Findings that differ from the spec

See the "Spec notes" section of the final report; the ones that matter to later tickets are repeated here for the record.

1. `cryptography_flutter` 2.3.4 marks `FlutterCryptography.enable()` deprecated: the plugin enables itself. The module therefore has no enable call, and there is nothing for `main.dart` to add. Whether the native path really runs on an iPhone is **not verified** (the iOS build compiled; it was not run on a device).
2. The spec writes associated data as `"lumen/v1" || user_id || ...`. A bare concatenation is ambiguous (`ab`+`c` equals `a`+`bc`), so every field is length-prefixed with 4 big-endian bytes. A test pins this. The server never recomputes it, so no schema impact, but any other implementation (LM-108 readers, a future Android client) must match it.
3. The spec's wrapped-key AAD omits the notebook id. I kept it as written (`user_id`, `key_id`, `purpose`, wrapping key version); the key id is random and unique, so the notebook binding adds little.
4. The master-key wrap and the check ciphertext use the all-zero key id (`KeyId.zero`) in their AAD, because the spec's AAD has a key id field but the master key has none. Document it in LM-92's DDL notes.
