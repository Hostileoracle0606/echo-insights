# LongMemEval through the iOS app's memory code

Runs the LongMemEval slice through the app's own Dart pipeline (`test/eval/ios_longmemeval_test.dart`): per turn the steps
`JournalNotifier` runs (notebook-scope retrieval → `ExtractGraphService.extract` with the session's real date → merge →
`commit_notebook` → `record_memory_facts`), then the live recall call (user scope) and its exact tool reply.
Answering and scoring reuse `eval/longmemeval/answer-contexts.ts`, the same step Mem0 and Graphiti were scored with.

Local Supabase only, with functions served. Env: `SUPABASE_URL`, `SUPABASE_ANON_KEY`, `SUPABASE_SERVICE_ROLE_KEY`,
`SUPABASE_JWT_SECRET` (or `SUPABASE_JWT_SIGNING_JWK`), `EMBED_INTERNAL_SECRET`, `GEMINI_API_KEY`.

```bash
node eval/ios/prepare.mjs longmemeval_oracle.json items.json 20 10
npx vite-node --config eval/memory/vite.config.ts eval/ios/server.ts -- --port 8787 --budget 800   # keep running
LME_ITEMS=items.json LME_OUT=ios-contexts.json flutter test test/eval/ios_longmemeval_test.dart
LME_ITEMS=items.json LME_OUT=ios-contexts.json flutter test --dart-define=MEMORY_QUERY_ROUTING_ENABLED=true test/eval/ios_longmemeval_test.dart
npx vite-node --config eval/memory/vite.config.ts eval/longmemeval/answer-contexts.ts -- --data longmemeval_oracle.json --contexts ios-contexts.json --out ios-answers.json
```

`server.ts` stands in for production: the extract-graph Lambda behind its authorizer, user setup, and the background
embedding job. Differences from a phone: no on-device name recognizer (only names already in memory are pseudonymized);
assistant lines are dropped (Lumen is a journal); state is reloaded from the server after each commit.
