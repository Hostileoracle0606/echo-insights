import { GetSecretValueCommand, SecretsManagerClient } from "@aws-sdk/client-secrets-manager";

import { authorizedUserId } from "./core.mjs";
import { createLazyMem0, isMem0Enabled } from "./mem0-runtime.mjs";
import { createMemoryBackfillHandler } from "./memory-backfill.mjs";

// POST /v1/memory/backfill: the device's pseudonymized journal into Mem0 (MP-07). Off (503) unless MEM0_ENABLED=true.
const secrets = new SecretsManagerClient({});
const readSecret = async (name) => {
  const arn = process.env[name]?.trim();
  if (!arn) throw new Error(`Missing required environment value: ${name}`);
  const result = await secrets.send(new GetSecretValueCommand({ SecretId: arn }));
  return result.SecretString ?? "";
};

const mem0 = createLazyMem0({
  enabled: isMem0Enabled(),
  readGeminiKey: () => readSecret("GEMINI_SECRET_ARN"),
  readConnectionString: () => readSecret("MEM0_DB_SECRET_ARN"),
});

const handle = createMemoryBackfillHandler({
  mem0,
  authorizedUserId,
  supabaseUrl: process.env.SUPABASE_URL,
  publishableKey: process.env.SUPABASE_PUBLISHABLE_KEY,
  fetchImpl: fetch,
});

export const handler = (event, context) => handle(event, context);
