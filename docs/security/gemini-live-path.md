# Gemini Live voice path: what Google receives (LM-101)

**Status:** findings, 2026-12-12 · **Checked against:** `phase3/base` (`3523650`; app code unchanged from `main` for this path) · **Ticket:** LM-101 in `docs/phase3-device-keys-tickets.md` · **Spec:** section 13 and the open item in section 17 of `docs/superpowers/specs/2026-11-16-zero-access-journal-design.md`

This is a read-through of the code, not a network capture. Nothing here changes behaviour. Citations are `file:line` on this commit. A claim marked *(unverified)* was not established from the repo.

## 1. Answer in short

1. **Live sends real names.** There is no name swap anywhere on the Live path. The device-side name swap (`PseudonymService`) is wired only to extraction, the closing card and the brief (the `pseudonyms:` arguments in `lib/providers/supabase_provider.dart` at `:116`, `:136`, `:174`). `lib/services/gemini_live_client.dart` has no reference to it. In `lib/providers/journal_provider.dart` its only calls are a warm-up for the card and brief (`:832-843`, result discarded) and two `forget` calls (`:1467`, `:1522`).
2. **What is redacted is only forgotten people.** The one filter on the Live path is `ForgetRedactor`, which turns a *forgotten* name into "someone" (`lib/logic/forget_redaction.dart:18`). It does not touch names the user has not forgotten.
3. **The spec's open item is closed on the code side.** "Live tool-result path pseudonymization (`journal_provider.dart` near 1874)": line 1874 is now inside notebook loading, not the tool path. The tool-result path is `onToolCall` (`journal_provider.dart:2344-2358`) to `_retrieveMemory` (`:1718-1761`) to `memoryToolResult` (`lib/services/retrieve_memory_service.dart:185-211`). It has no swap. Tool results carry real entity names and the user's own past quotes.
4. **Correction to spec section 13.** The spec says the *system instruction* "can carry retrieved memory and the opening brief". It does not: the system instruction is a fixed constant (`lib/logic/conversation_policy.dart:28`, a raw string with no interpolation) sent unchanged in setup (`gemini_live_client.dart:223-227`). The memory and brief ride in a separate **context message** (`client_content`) sent before the first reply (section 3). The privacy conclusion is the same; the mechanism wording should be fixed in the spec.

## 2. Connection

| Fact | Evidence |
|---|---|
| The phone connects straight to Google over a WebSocket, `wss://generativelanguage.googleapis.com/ws/...BidiGenerateContentConstrained`, with the token in the query string. No Lumen server is in the audio path. | `gemini_live_client.dart:138-143` |
| The token is minted by the `live-session` Lambda: 30-minute life, `uses: 1`. The Lambda receives the user's JWT and checks the notebook exists; it never sees audio or text. | `infra/lambda/live-session/core.mjs:29` (lifetime constant), `:125` (expiry), `:143` (`uses: 1`) |
| Model `gemini-3.1-flash-live-preview`. | `infra/lib/infra-stack.ts:111` |
| Session resumption is requested, so Google holds session state to resume a dropped connection. | `gemini_live_client.dart:244-247` |
| Audio and input and output transcription are all requested, so Google produces transcripts of both sides (it returns them; whether it stores them is Google's policy). | `gemini_live_client.dart:239-240` |
| Reconnects reuse the same token while it lasts, else fetch a new one; a rebuild or a forget re-sends context (section 3). | `journal_provider.dart:2498-2560` |

## 3. What is sent, item by item

| # | What | Real names? | Earlier sessions? | Evidence |
|---|---|---|---|---|
| 1 | **Microphone audio**, PCM 16 kHz, streamed continuously, including audio buffered before the socket opens (up to 15 s). | The user's voice, so yes, whatever is said. | no | `gemini_live_client.dart:263-315` (mime type `:308`); pre-connect buffer `journal_provider.dart:2170`, `:2380` |
| 2 | **System instruction**: the fixed persona and rules. Contains no user data. | n/a | no | `conversation_policy.dart:28`; sent at `gemini_live_client.dart:223-227`; passed from `journal_provider.dart:3343` |
| 3 | **Tool declarations** (`get_relevant_memory`, `correct_memory`): static text. | n/a | no | `journal_provider.dart:2904-2960` |
| 4 | **Context message** before the first reply (`client_content`, `turn_complete: false`), assembled by `openingContext(...)` and `sendHistory(...)`. Its parts: | | | `journal_provider.dart:2444-2460`; `gemini_live_client.dart:331-366`; `conversation_policy.dart:135-148` |
| 4a | `[graph summary]` as JSON: every entity **name** and type in the open notebook, mention counts, per-entity open questions, thin-entity names, relations that are uncertain (source, label, target), bridge pairs, what Lumen already asked, and the session-state note (open threads, paused topics, commitments, covered names). | **Yes.** Entity names are as saved. | Only the **open notebook's** graph, not the whole account. | `journal_provider.dart:1569-1626` |
| 4b | `[opening said]`: the exact greeting line Lumen played. When the brief was chosen, this line contains the **real** name(s) from the brief. | Yes | Yes (it summarises earlier sessions) | `journal_provider.dart:2456`, `:2660-2685`; the brief is restored to real names before it is stored: `lib/services/session_brief_service.dart:257-283` |
| 4c | `[session brief]` as JSON: `focus` and `openingThread` from the previous sessions' brief (new notebook only). | Yes (restored to real names) | **Yes** | `conversation_policy.dart:135-148`; `session_brief_service.dart:257-283` |
| 4d | **Earlier turns of this notebook** when a notebook with history is continued: up to 20 turns / 8,000 characters, newest last; if there are no turns, the notebook's saved journal entries (the user's own words). Followed by the note "This continues an earlier conversation...". | Yes | Yes (earlier sessions of the same notebook) | `lib/logic/resume_context.dart:22-55`, `:7-9`; `journal_provider.dart:2446-2452`, `:860-877` |
| 5 | **Typed turns** from the keyboard go as `realtime_input.text`. | Yes | no | `gemini_live_client.dart:371-379`; `journal_provider.dart:2073`, `:2556` |
| 6 | **Tool result for `get_relevant_memory`**: `context` (related entities and how they connect) and `quotes` (the user's own past words with a spoken "when"), or `status` + `answer` + `quotes` when memory-query routing is on. The search is **user scope**: it covers every conversation the user has had, not only this notebook. | **Yes**, real names and the user's real sentences. | **Yes, this is the main route for earlier-session memory.** | `journal_provider.dart:1718-1761` (scope `:1752`); `retrieve_memory_service.dart:185-211`; response sent by `gemini_live_client.dart:381-394`; 4-second tool timeout `:132`, `:493` |
| 7 | The tool result gets a `conversationSoFar` note added: what Lumen already asked, what the user set aside. | Yes (forgotten names redacted only) | this session | `journal_provider.dart:2355-2358` |
| 8 | **Tool result for `correct_memory`**: a read-back sentence built by the database, status words. | Yes (it names the fact being corrected) | Yes | `journal_provider.dart:1640-1700` |
| 9 | After a **rebuild** (only when the build sets `CONTEXT_REBUILD_ENABLED=true`, off by default) or after **forgetting** someone mid-session, a fresh context message is sent: current facts for the 60 most recently seen entities, session state, last turns, the graph summary. | Yes | Yes (facts are across sessions in this notebook's entities) | `lib/env.dart:79-81`; `journal_provider.dart:497-560`, `:2530-2545`, `:3310-3320` |

What is **not** sent on this path: the account email or id (the token authorises the socket and carries no Lumen identity to Google beyond the Google API project), notebook ids, or database rows. *(The token's own contents are Google's; unverified.)*

## 4. Real names, audio and earlier-session memory, plainly

- **Audio:** everything the user says, live, for as long as the session runs, and typed text as well. There is no local filtering of speech.
- **Real names:** every name the user speaks, plus every entity name in the open notebook's graph summary, plus every name in a retrieved memory result or quote, plus the opening line and brief. The only names that are changed are people the user **forgot**, which become "someone" (`forget_redaction.dart:18`, applied at e.g. `journal_provider.dart:873`, `:1723-1725`).
- **A name the user has not forgotten is sent as spoken**, including nicknames and names the device's name map would not have caught.
- **Earlier-session memory** reaches Google in three ways: (a) the retrieval tool result (item 6), which searches the whole account; (b) the brief and opening line (4b, 4c); (c) the earlier turns of a continued notebook (4d). The graph summary (4a) covers the open notebook only.
- **Which results are redacted for forgotten people is partly server-side.** The `retrieve-memory` function redacts forgotten names for the model-routed answer path (`supabase/functions/retrieve-memory/memory-query.ts:58`). That the plain `context` and quote path is redacted by the database reads (`get_entity_mentions` and the graph read) is the design stated in `forget_redaction.dart:40-50`, but I did not trace those SQL functions in this pass *(unverified here; covered by LM-63's tests)*.

## 5. What does not change in Phase 3

Phase 3 encrypts what is stored and moves text jobs to the device (spec sections 7 and 10). Moving search to the device does not change item 6: the phone would decrypt the memory and hand it to Gemini just the same (spec section 10, last bullet). So storage encryption does not reduce what Live sends. The copy must never imply it.

One difference to watch in the build: today the retrieval tool result comes from the server. Once search runs on the device (LM-95), the result is built on the phone from decrypted data. That makes it **possible** to swap names in the tool result later, but nothing in Phase 3 does it, and the Live system instruction and the user's voice would still carry real names. LM-101 therefore states the path and does not propose a swap.

## 6. What Google does with it: not established

All *(unverified)*:

- Whether Live audio and transcripts are retained, for how long, and whether the paid-tier terms apply identically to the Live API and to a constrained ephemeral token. `docs/security/ai-processing.md` section 6 and ruling R13 are the existing statement; the Live API is not separately addressed in this pass.
- Whether session resumption (`session_resumption`, `gemini_live_client.dart:244`) stores context at Google beyond the socket's life.
- `paidTierVerified` is `false` (`lib/privacy/privacy_claims.dart:12`); the Google line is therefore the hedged version until LM-123.

## 7. Unverified, and where it would be checked

| Item | How to check |
|---|---|
| Wire contents (what Google actually receives) | Run a session on a device against staging with a network proxy (user step). Not done; this document is from reading the code only. The Live path is not in the shared log (`privacy_claims.dart` `sharedLogClaim`), so the app cannot show it either. |
| Server-side redaction of the `context` and `quotes` on the retrieval path (section 4, last bullet) | Read `get_entity_mentions` and the user-graph read in the SQL, or LM-63's pgTAP. |
| Google's retention of Live traffic | Google's written answer to the four questions in `ai-processing.md` section 4 (LM-123). |
| The `live-session` token contents and `core.mjs` constraint list in full | Read `infra/lambda/live-session/core.mjs:120-170`; only the lifetime and `uses: 1` were checked here. |
| `test/privacy_copy_test.dart` coverage | It asserts the Live wording (`:75-77`: "your voice goes to Google live", "with names as you said them", "Google's voice with real names"), but there is **no encryption claim yet** to tie it to. The "Live line wherever storage encryption is claimed" assertion (LM-101 acceptance criterion) can only be written with LM-110, because the claim it guards does not exist. |

## 8. Suggested wording (proposals only, not applied)

Per the ticket, `lib/` and `privacy_claims.dart` are not edited here. Changing app copy is LM-110.

### 8.1 Spec section 13, proposed replacement

> **13. Gemini Live voice path (LM-101).**
> Phase 3 encrypts what Lumen stores. It does **not** change the Live voice path, and the name swap that protects extraction, cards and briefs does **not** apply to it.
>
> - During a live session the phone talks straight to Google over a WebSocket, with a 30-minute single-use token from our broker. Our servers do not see the audio (`gemini_live_client.dart:138-143`, `infra/lambda/live-session/core.mjs:29`). The model is `gemini-3.1-flash-live-preview` (`infra-stack.ts:111`).
> - Google receives: the user's microphone audio and any typed text; a context message at the start containing the open notebook's graph summary (entity names, open questions), the opening line and brief for a new conversation, or the earlier turns for a continued one; and the result of every memory lookup the model makes, which searches the user's whole history and returns entity names and the user's own past sentences. The system instruction itself is fixed and holds no user data (`conversation_policy.dart:28`).
> - Names are sent as spoken. The only change is that a person the user has **forgotten** becomes "someone" (`forget_redaction.dart:18`). A nickname or any name not forgotten goes through.
> - Encrypting storage does not reduce this: the phone decrypts memory to give it to Gemini (section 10).
> - Every Phase 3 claim, the "Who hears you" screen and the security page must say that Live sees real names and audio. `test/privacy_copy_test.dart` asserts the Live line is present wherever storage encryption is claimed (LM-110).
>
> *(The earlier text said the system instruction can carry memory and the brief. It cannot; they travel in a context message. Section 17's item on `journal_provider.dart` near 1874 is resolved: the path is `onToolCall` at `:2344`, and it has no swap.)*

### 8.2 "Who hears you" screen, proposed Live paragraph

Today `googleDetail` (`lib/privacy/privacy_claims.dart:41-53`) already says voice goes to Google live, that earlier conversations and the opening brief can ride along, and that names are as said. Proposed text for the Phase 3 build, to sit **next to** any encryption line so it can't be read as a promise about voice:

> **Talking to Lumen.** When you talk, your voice goes to Google live, so Lumen can answer. Lumen also tells Google what it needs to remember: the people and places in this journal, things you said in earlier conversations, and the line it opened with. Google gets those with the real names, as you said them. Locking your journal protects what is saved, not what Google hears while you talk. If you don't want Google to hear something, turn on "Off the record" or don't say it.

Notes for the LM-110 reviewer:

- "Off the record" does **not** stop Google hearing the audio; its existing claim says so ("Your voice still goes to Google so Lumen can answer", `privacy_claims.dart:111-113`). The last sentence above should be checked against that: if the user wants a line they can act on, "don't say it" is the honest one, and "Off the record" should be offered only for what is **saved**.
- Do not say "keeps nothing" or "private" anywhere near this paragraph.
- Do not say Google deletes it, or how long it keeps it: that is *(unverified)* (section 6).
- The "can't read your journal" line (gated by LM-106 and LM-109) must not appear on a screen that omits this paragraph.
