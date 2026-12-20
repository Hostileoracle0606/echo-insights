# Graph extraction: request v3 (LM-94)

`POST /v1/notebooks/{notebookId}/extractions`. The runtime accepts **only**
`"version": 3`; a body without it, or with another value, is
`400 invalidRequest`. (The older body had no version and relied on the runtime
to redact forgotten names and read fact keys from the database. Nothing has
shipped, so there is no dual mode.)

## What the runtime does and does not do

- It reads one thing from the database, as the user (RLS): `GET notebooks`
  with `select=id`, to check the notebook exists for this user. No text.
- It calls no database function (no redaction, no fact-key lookup, no
  snapshot, no save). It writes nothing to the database.
- It calls Gemini with the text the app sent and returns the patch.
- **The one place it keeps anything:** the DynamoDB idempotency cache holds the
  returned patch (stand-in names, descriptions, relation labels) and a hash of
  the input for 7 days, keyed by user, notebook, turn id and extractor
  version. This is the decided exception (spec section 7: kept until the Phase
  3 rollout, LM-111, which removes it). After removal, idempotency is on the
  device (LM-102).

## Request

```json
{
  "version": 3,
  "turnId": "...",
  "extractorVersion": "gemini/extract_graph/v2#ps-...",
  "text": "Anika is moving to Corvale next month.",
  "mode": "granular",
  "spokenAt": "2026-12-14T09:12:00-05:00",
  "context": {
    "entities": [{ "id": "stand-in-slug", "name": "Anika", "type": "person", "description": "..." }],
    "relations": [{ "id": "...", "source": "stand-in-slug", "target": "...", "label": "..." }],
    "recentConversation": [{ "role": "user", "text": "..." }],
    "answeringFollowUp": null
  },
  "factKeys": [{ "entityId": "stand-in-slug", "attribute": "favourite_food", "unit": null }]
}
```

- Everything is **already swapped and redacted by the phone**: names are
  stand-ins; a forgotten name is "someone". The runtime cannot check this and
  does not try (it cannot read the forgotten list). A forgotten name reaching
  Gemini is prevented only by the phone (LM-96's interface; its launch gate is
  a test that intercepts every handover).
- `context.entities[].id` and `relations[].id` are made on the phone from the
  stand-ins, for this request only. They are not the notebook's row ids.
- `factKeys` (optional, at most 60): the attribute names already recorded for
  the entities in `context`, keyed by the same request ids. `entityId` must be
  an id from `context.entities`; `attribute` (at most 80 characters) and `unit`
  (at most 40) have had names swapped. Before v3 the runtime read these from
  the database.
- All other limits are as before (`text` 6 to 50 000 characters, 20 entities,
  30 relations, 4 recent turns).

## Responses

Unchanged: `200 {"patch": {...}}`, `409 inProgress` / `requestIdReused`,
`429`, `502 invalidProviderResponse`, `503 providerUnavailable`, `400
invalidRequest`, `401`, `404 notFound`. A 503 no longer means "redaction
failed": the runtime does not redact.

The patch is the model's, with the same shape as before; the phone swaps names
back, merges it (`lib/logic/merge.dart`), seals the rows and saves ciphertext
through `commit_notebook`'s `putEncrypted` kind.
