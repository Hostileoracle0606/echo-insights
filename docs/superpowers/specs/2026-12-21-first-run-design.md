# First run: introducing new people to Lumen

**Date:** 2026-12-21 · **Status:** reviewed against the code, approved by the owner 2026-12-21 · **Platform:** iPhone app only (`lib/`)
**Prototype:** `docs/prototypes/first-run/index.html` (clickable; the look, copy, motion and pacing to match). Where this document and the prototype differ, this document wins; the differences are listed under "Changes from the prototype".

## Why

A new person today sees a sign-up form titled "Create Lumen", then a nearly empty home screen. Tapping **New notebook** then puts "Who hears you", a 12-word recovery phrase with a confirmation, and the microphone prompt in front of them, before Lumen has shown them anything.

The owner wants the opening to feel like an experience: polished, with small things to touch, and answering "what is this and why should I care?". The reference is Claude Duet's introduction: each promise is a small working piece of the product, with one living mark running through it. We borrow that pattern, not its look.

## Goals

1. Within the first four screens a new person has talked to Lumen, seen what it remembers, seen how it picks up a thread, and seen it forget.
2. Sign-in, privacy, key and microphone are each explained before they are asked for, and nothing new interrupts between the end of setup and the first conversation.
3. It feels like Lumen: existing colours, Fraunces and Inter, warm motion, its real recorded voice.

## Non-goals

- Google sign-in, text-only conversations without a microphone, a replay entry in settings, analytics, dark mode, localisation, the web app.
- Changing how keys, the recovery phrase or privacy settings work.

## Anti-goals

- A slideshow people swipe past. Every intro screen has something to do.
- Claims the app does not keep. Copy describes today's behaviour only.
- Any network call, account, recording or stored content during the introduction.

## Approaches

1. **A short story you play through** (chosen by the owner, 2026-12-21, from the prototype). Four interactive screens tied together by a thought the person picks. Most work; the experience asked for.
2. **Swipeable slides with small animations.** Quicker, but it is what people skip.
3. **A real conversation before sign-up.** Strongest, but Lumen needs an account and a key before it may record anything, so it would mean an anonymous mode.

## The flow

### Part A: the introduction (signed out, first launch of this install)

One route, `/welcome`, holding five scenes. The **light** (the amber dot in "Lumen.") is one widget that glides and resizes between scenes.

| Scene | What the person does | Notes |
|---|---|---|
| A1 Opening | Taps the light to hear the recorded greeting | The words "Hi, I'm Lumen. What's on your mind today?" appear on their own. Buttons: **Show me**, **I already have an account** |
| A2 Talk | Picks one of three thoughts, holds the light; words appear while held; letting go pauses; a quick tap plays to the end | Scripted text. No microphone is used. Then Lumen's reply appears and **See what it kept** enables |
| A3 Remember | Taps or drags four things picked out of what was said | Nodes spring back, one fact card below |
| A4 Return | Drags the light along an arc: Today, Tomorrow, In a few days, Next week | Each stop is another conversation, with its own opening line; the light settles on the nearest stop. The lines never mention how much time has passed, and nothing goes past a week: the app writes one line when a conversation closes and drops it after 21 days |
| A5 Forget | Removes a memory, with Keep or Forget; flips **Off the record**; opens **Who hears you?** | Forgetting a person also changes their name to "someone" in the other rows. "Who hears you?" shows the wording for an account with a key (`sealedAccount: true`, no old rows), which is what every new account becomes, and does not mark the screen as seen |

Back, four progress dashes and **Skip** show on A2 to A5. Skip and **Make it mine** go to Part B; **I already have an account** goes to `/auth/login`. The three stories, their facts, replies and follow-up lines are in the prototype's `stories` array and are used word for word.

**Seen once per install.** The marker is written when the person leaves the introduction for any `/auth` screen, and also whenever the app sees a signed-in account, so people already using Lumen never meet it after signing out. Quitting midway starts it again from A1.

**Routing rules**
- Signed out, not seen, no login notice waiting, and not already on `/welcome` or `/auth/*`: go to `/welcome`.
- Signed out otherwise: `/auth/login`, as today. A waiting notice (such as "Your account is deleted.") always wins over the introduction.
- Signed in: `/welcome` and `/auth/*` go to `/dashboard`.
- While auth is still loading at launch, use the session Supabase already restored, so a signed-in person is never sent to `/welcome` for a moment.
- The marker is held in memory and **read, not watched**, by the router; it is set before navigating. Watching it would rebuild the router and bounce the person.

### Part B: account

`/auth/start`, "Your turn." with Apple's own button, **Use my email** (to the existing `/auth/signup`) and **I already have an account** (to `/auth/login`). The existing sign-in code is reused unchanged. `/auth/signup` and `/auth/login` keep their fields and behaviour and take the same type and button style. After an email sign-up that needs confirming, the form is replaced by "Check your email, then sign in" with a **Sign in** button.

### Part C: getting ready (signed in)

Today `_privacyGate` in `journal_screen.dart` runs "Who hears you" and then the key check before any conversation. That becomes one shared function, `prepareForConversation`, with a third step added. **It is the only path**, called from two places, and each step skips itself when it is already done:

| Step | Content | Shown when | Out |
|---|---|---|---|
| C1 Who hears you | The existing screen. Its button reads "Got it" instead of "Got it, start", because more may follow | The account has not seen it (recorded as today) | Continue; closing stops |
| C2 Your key | New explanation: the key lives on this phone, twelve words are the spare; two expandable questions. It **replaces** the explanation step in `RecoverySetupScreen`; the phrase and confirm steps are unchanged | `needsSetup` | **I have a pen. Show my words**, or **Not now**, which stops |
| C3 Microphone | "Lumen listens when the light is on." | Permission not granted | **Turn on the microphone** → iOS prompt; **Not now** stops |

- **Called from home** automatically, once per app launch, only for a signed-in account with **no notebooks** and `needsSetup`. If every step finishes, a notebook is created and opened exactly as **New notebook** does (that code moves out of the button so both share it). If any step stops, the person is on home and can look around.
- **Called from the conversation gate** as today. If any step stops, no conversation starts. When everything was done from home, nothing shows here.
- **Existing accounts** with notebooks but no key get no automatic setup. They meet C2 at their next conversation, as now.
- **Refused microphone:** iOS will not ask twice. C3 then explains Settings, Lumen, Microphone, with **Back to home**. This needs a native call that tells "not asked yet" from "refused"; today's returns only yes or no.
- **A failed key check** (offline, phone locked) shows today's message from the gate, and nothing automatic from home.
- `KeyRestorePrompt` keeps priority; its status and `needsSetup` exclude each other.

### Part D: the first conversation

Three starters appear under Lumen's greeting in the first-ever conversation: "Something from today", "Someone I keep thinking about", "I don't know where to start".

- They show only when the opening was the introduction clip, the session is live, **the greeting has finished**, and the person has said nothing yet.
- Tapping one pauses the microphone, as the composer does, and sends the sentence as a typed turn once the pause has taken effect. Then the microphone comes back and Lumen goes on listening. If the sentence cannot be sent, the starters stay, the microphone comes back and a short message says it could not be sent.
- They go once anything is said, typed or sent.
- If the app could not tell at sign-in that the account is new, there are no starters. That is acceptable.

## Changes from the prototype

| Prototype | Build | Why |
|---|---|---|
| "I'd rather type" at the microphone | "Not now" | A conversation, typed or spoken, needs microphone permission today |
| Short "Who hears you?" sheet in A5 | Opens the existing screen's content, not marked as seen | One source of privacy wording; "seen" is stored per account and there is none yet |
| Setup goes key, microphone | Who hears you, key, microphone | The existing screen must be seen before the first conversation |
| "Later, before my first conversation" on the key screen | "Not now" | The same screen also appears at the moment a conversation starts |
| Custom Apple button | Apple's own button | Apple's rules |

## Constraints

- **Keys come first.** Nothing may be recorded or saved until the account's keys exist. The gate in `journal_screen.dart` stays as the safety net and is not weakened.
- **The router must stop rebuilding on every auth event.** Today `routerProvider` watches the whole auth value, and a new Apple account fires two events (sign-in, then saving the name). The second would tear down setup, possibly with the twelve words on screen. It must watch only the account id. "Already offered this launch" lives in an account-scoped provider, not in a widget.
- **`authRedirect` is synchronous.** The marker is loaded in `main()` before `runApp`.
- **Accessibility.** Reduced motion: the light and scenes cut or cross-fade, nodes hold still. VoiceOver: every interaction has a labelled button or adjustable equivalent (tap instead of hold; the time drag is an adjustable control). Text scales to 200% by scrolling, with the main button reachable. Touch targets are 44 pt or more.
- **Small phones.** Everything works at 375 × 667.
- **Sound.** The greeting plays only on a tap, respects the silent switch, and must leave the audio session ready for the voice engine, including when the engine is already running after a sign-out in the same launch: put the previous category back when the clip ends.
- **Haptics.** Light impact on hold start and on Forget; selection click at each time stop.

## How it is put together

- `lib/screens/welcome/`: the flow, one file per scene, and the shared light widget. Pure presentation.
- `lib/logic/intro_stories.dart`: the stories as constants, and the pure state (picked story, words said, time stop, removed items).
- `lib/services/intro_seen_store.dart`: a marker file in the application support directory, which goes when the app is deleted. Unreadable means "not seen"; a failed write is ignored.
- `lib/screens/setup/`: `prepareForConversation`, the key explanation and the microphone screen, plus a prompt widget on the dashboard modelled on `KeyRestorePrompt`.
- `WhoHearsYouScreen` already takes its state as parameters; it gains a button label and is used as is in A5 and C1.
- `lumen/clip` method channel in `ios/Runner`: plays one bundled clip with `AVAudioPlayer` in the ambient category. The app has no general audio player, and the voice engine opens the microphone.
- A microphone permission state call (not asked, refused, granted) in the voice engine plugin.
- `authRedirect` gains `introSeen` and `hasLoginNotice`.

## Copy

The prototype's copy is the draft. These lines make a privacy or security promise, so **the owner approves them before a release build**. They stay out of `lib/privacy/privacy_claims.dart`'s banned phrases, and `test/privacy_copy_test.dart` is extended to cover the new files.

1. A4: "When you open a new conversation, Lumen can pick up where you left off. It never messages you in between."
2. A5, forgetting a person: "Maya is forgotten. Lumen won't bring them up again." Removing anything else: "Lumen will stop using this."
3. A5, off the record: "Lumen won't save what you say while this is on. Your voice still goes to Google so Lumen can answer."
4. B: "Nothing from the introduction was saved."
5. C2: "Your conversations get their own key. It lives on this phone. Twelve words are your spare, so grab a pen and paper." (The last clause was added after the design was approved, from the prototype.) On losing both: "Then your saved conversations stay locked for good, even for us. What Lumen remembers about people and places is stored separately."
6. C3: "Lumen listens when the light is on. Only during a conversation, and you can pause the microphone at any time."

Lines 5 and 6 are only shown to an account setting up a key. Line 5 stays behind the existing owner-approval switch (`lib/privacy/draft_copy.dart`): until it is approved, release builds show today's explanation in the new layout (that text is marked "not signed off" too, so approving line 5 settles both).

## Testing

- **Unit:** redirect rules (signed in or out, seen or not, auth loading, waiting login notice, marking seen while leaving); the router surviving a second auth event for the same account; the seen store (missing, corrupt, failed write); story state (pause, resume, finish, time stops, "someone" replacement); when setup shows.
- **Widget:** each scene's main interaction; skip and back; reduced motion; 200% text and 375 × 667 without overflow; getting-ready order and each way of stopping; no automatic setup for an account with notebooks; refused microphone; already-seen privacy screen; starters wait for the greeting, survive a failed send, and go after a turn.
- **Existing:** key gate, router, dashboard and privacy copy tests still pass; the gate still blocks a conversation without a key.
- **By eye:** preview images of every screen through `preview_capture_test.dart`, compared with the prototype; the introduction run in the Simulator.
- **On a real iPhone (owner):** the key step, the greeting with the silent switch on and off, and the first conversation's audio after it. The Simulator has no Secure Enclave.

## Build order

1. Router fix (account id only), seen store, redirect rules and an empty `/welcome` route.
2. The light, A1 and A2, with the clip player.
3. A3, A4 and A5.
4. `/auth/start` and the restyled sign-in screens.
5. `prepareForConversation`, the key explanation, the microphone screen and setup on the home screen.
6. First-conversation starters.
7. Accessibility, small-phone and preview passes; owner copy sign-off.

Steps 1 to 4 ship value on their own. Step 5 touches the key flow and gets its own review.

## Left to the builder

Exact curves and durations (match the prototype by eye), file splits within the folders above, and how the light tracks its anchors.
