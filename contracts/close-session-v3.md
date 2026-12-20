# Close session and brief: request v3 (LM-93)

Supersedes `close-session-v2.md` and the request sections of
`session-brief-v1.md`. The runtime accepts **only** `"version": 3` on
`POST /v1/notebooks/{notebookId}/close` and `/brief`; a body without it, or
with `2`, is `400 invalidRequest`. (The older shapes read the database and
saved plaintext; nothing has shipped, so there is no dual mode.)

## What the runtime does and does not do

- It reads one thing from the database, as the user (RLS): the notebook's
  flags (`id, revision, conversation_mode, transcript_forgotten_at`, and
  `ended_at` for the brief) and, for the brief, the stored brief's
  `source_notebook_id, source_revision, created_at`. None of that is text.
- It does not read turns, entities, follow-ups, cards, briefs or audio. It
  calls no database function. Its database client has no way to write.
- It calls Gemini with the text the app sent (names swapped for stand-ins on
  the device, forgotten names already redacted on the device, as
  `extract-graph` does) and returns plain text. Nothing is kept: no cache, no
  log of text.
- The app seals the result with the device key and saves the ciphertext with
  `save_session_card_enc` / `save_session_brief_enc` (LM-92).

## Close

```json
{
  "version": 3,
  "draft": false,
  "turns": [{ "speaker": "user", "text": "Anika is moving to Corvale.", "spokenAt": "..." }],
  "candidates": [{ "key": "3b1f...(64 hex)", "name": "Anika", "type": "person", "isNew": false }],
  "sourceRevision": 7
}
```

- `turns`: as v2 (1 to 1000, 25 000 characters each, 125 000 in all).
- `candidates`: the entities the card may remember, in the order the app chose
  (at most 20; the runtime offers the first 8). `key` is
  `sha256("<notebookId>:<entityId>")` in hex, never the id (an id is the real
  name's slug); `name` is the stand-in; `type` is an entity type (anything
  else is `other`); `isNew` is true when only this conversation mentions it.
- `sourceRevision` (required): the revision the app read before the turns. The
  card's `sourceRevision` is the lower of it and the notebook's.

| Status | Body |
|---|---|
| 200 | `{"status":"ready","card":{...}}`: an unsaved card. `remember[].entityId` is the candidate's `key`, `name` its stand-in; the app puts its own ids and real names back. |
| 200 | `{"status":"unchanged"}`: the notebook's transcript was trimmed by auto-forget, so no card is written. The app keeps the card it has. |
| 400 / 401 / 404 / 422 / 429 / 501 / 502 / 503 | `{"status":"rejected","code":...}` |

There is no `409 stale` from the runtime any more: it saves nothing. The save
(`save_session_card_enc`) answers `stale` and the app asks again.

## Brief

Two requests, as before.

Write: `{ "version": 3, "turns", "previous", "followUps", "questions",
"topEntities", "standIns", "sourceRevision" }` (all text with names swapped
and forgotten names redacted; `sourceRevision` required). Answers
`{"status":"ready","brief":{focus,openingThread,openingLine},"sourceRevision",
"speakToken"}` or `{"status":"unchanged"}`.

Speak: `{ "version": 3, "speak": { "openingLine", "speakToken" } }`. Answers
`{"status":"ready","audioBase64","sampleRate","openingLine","sourceRevision"}`.

**The spoken opening line carries the real name to the text-to-speech model
(decided 2026-12-12).** The speak request is the one place a real name
reaches Google besides the live voice session. The runtime checks that the line
is the written line with only its stand-in slots changed, each to a name of up
to 8 words. Until LM-93 it also checked each name against the user's own
entity names, read from the database; under encryption the server holds no
names, so that check is gone and a slot takes any name of up to 8 words.
