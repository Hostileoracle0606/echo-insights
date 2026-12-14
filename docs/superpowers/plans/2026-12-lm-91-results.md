# LM-91 results: recovery phrase flow and copy

**Date:** 2026-12-13 · **Branch:** `phase3/lm-91-recovery-flow` · **Ticket:** LM-91 · **Depends on:** LM-90 (`lib/crypto`, unchanged).

## Status

| Item | Status |
|---|---|
| Controllers (setup, re-entry, show-later), unit tested with `FakeKeyManager` | Built, 20 tests pass |
| Screens (setup, re-entry, show-later), widget tested | Built, 9 widget tests pass |
| All copy in one file, `lib/crypto_ui/recovery_copy.dart` | Built. **Copy NOT signed off by the user.** |
| Screenshot / recording block (`ScreenCaptureGuard` in `ios/Runner/AppDelegate.swift`) | Compiles for the Simulator. **UNVERIFIED on any device.** |
| Wiring into onboarding, settings, sign-in routing | **Not done** (see Gaps) |
| Second-simulator re-entry test | **NOT RUN** (checklist below) |

## Files

- `lib/crypto_ui/recovery_copy.dart`: every user-visible string. The loss warning is the ticket draft, verbatim (a test pins it).
- `recovery_setup_controller.dart`, `recovery_entry_controller.dart`, `recovery_show_controller.dart`: state and logic, no widgets.
- `recovery_setup_screen.dart`, `recovery_entry_screen.dart`, `recovery_show_screen.dart`, `recovery_widgets.dart`: UI in the app's theme.
- `recovery_word_list.dart`: word list interface for autocomplete.
- `secure_screen.dart`: Dart side of the capture guard (counted, so stacked screens do not switch it off early).
- `ios/Runner/AppDelegate.swift`: `ScreenCaptureGuard`, channel `lumen/secure_screen`.
- Tests: `test/crypto_ui/recovery_controllers_test.dart`, `recovery_screens_test.dart`.

## Acceptance criteria

- **Setup cannot complete without confirmation.** `submitConfirmation` is the only path to `onComplete`; tests cover empty, short and wrong answers (no completion) and a correct answer (one completion).
- **Wrong words refused, no hint which.** Three random positions of twelve. A wrong answer sets one flag and one fixed message whichever word is wrong (tested for each position). Re-entry flags a word only when it is not on the BIP-39 list (the list allows that); a bad checksum and a wrong-but-valid phrase give two fixed messages naming no word.
- **Warning before the phrase and at confirmation.** The explanation screen shows the loss warning with no phrase on screen; the confirmation screen shows it again with no words on screen (widget test). It also shows under the phrase and under "Show my recovery phrase".
- **Re-entry restores access.** Tested on two `FakeKeyManager` phones: the second restores from the phrase and the first phone's bundle, then decrypts a record the first sealed. The real second-simulator run is not done.
- **Show later behind re-auth.** `RecoveryShowController.reveal` asks `reauth` first; denied means `recoveryPhrase()` is never called (tested). The screen uses LM-47's `requireReauth`. Words hide on Hide and whenever the app leaves the foreground.
- **Copy sign-off.** Open.

## Phrase handling

No `Clipboard`, `SelectableText`, share, print or log call exists in `lib/crypto_ui` (a source scan test). The phrase grid is plain `Text` in a disabled selection container. Word fields have no suggestions, autocorrect, selection or context menu (so no copy or paste). A test runs a full setup, re-entry and show with the zone's `print` captured and checks no phrase word appears. The controllers drop the words after completion, after restore and on dispose. The app stores the phrase nowhere; the device blob is LM-90's.

## Gaps and honest caveats

1. **Word list not exported.** `lib/crypto/lumen_crypto.dart` does not export the BIP-39 list. `recovery_word_list.dart` imports `lib/crypto/src/bip39_wordlist.dart` directly (the one import past the module's door). A one-line `export` in `lumen_crypto.dart` fixes it; I did not touch `lib/crypto`.
2. **Key manager API otherwise sufficient.** `recoveryPhrase()` exists, so show-later needed no change.
3. **Not wired.** Nothing routes to these screens yet. `onComplete` (upload the bundle and suppression key) and `fetchBundle` (read the bundle from the server) are injected callbacks for the later tickets.
4. **Abandoned setup.** `start()` calls `createAccountKeys`, which already stores this phone's blob. Backing out after that leaves a blob with no uploaded bundle; starting again creates new keys over it. Setup that has not uploaded the bundle should be treated as not started by the wiring ticket.
5. **Re-auth passes on a phone with no passcode or biometrics** (existing `requireReauth` behaviour).
6. **Screen capture guard is a technique, not a documented API.** It re-parents the root view's layer under a secure text field's layer, which iOS leaves out of screenshots and recordings. If the layer shape differs it does nothing and leaves the app untouched. Also an opaque cover goes up while `UIScreen.isCaptured`. Risks to check on a device: touches or keyboard breaking while on, layout shift, the Face ID sheet, behaviour after turning off, and iOS version differences. Easy off-switch: stop wrapping screens in `SecureScreen`.
7. Hardware not used: nothing here ran on a Secure Enclave or real iPhone.
8. Only these tests were run: `test/crypto_ui` (29 pass), `test/crypto` (46 of 46 pass). The full suite was not run.

## Device test checklist (user)

1. Build to two simulators (A, B), signed in as the same account once wiring exists. Note: simulators have no Secure Enclave, so the real key vault says `no_secure_enclave`; the second-simulator test needs a vault shim or two real phones. Say if you want a debug shim.
2. On A: run setup. Check the warning shows before the words, words are numbered, confirmation asks three words, a wrong word is refused with no hint, setup finishes only on right words.
3. On B (fresh install): enter the 12 words using autocomplete. Expect the same journal to open. Try a wrong phrase and a swapped-word phrase: fixed messages.
4. On A: Settings, "Show my recovery phrase": Face ID prompt first; words hide when you switch apps.
5. Real iPhone: while on a phrase screen, take a screenshot and start a screen recording. Expect black or blank for the words, and a blank cover while recording. Record the iOS version. Check typing and scrolling still work, and that normal screens are not black afterwards.
6. Read all copy in `recovery_copy.dart` and sign off or edit.
