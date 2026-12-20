import { GetSecretValueCommand, SecretsManagerClient } from "@aws-sdk/client-secrets-manager";

import { createLazyMem0, isMem0Enabled } from "./mem0-runtime.mjs";
import { createMemoryEraseHandler } from "./memory-erase.mjs";

// POST /v1/memory/erase: drains public.mem0_erasures. Called by pg_net / pg_cron with x-internal-secret
// (no user authorizer). Off (503, nothing claimed) unless MEM0_ENABLED=true.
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

const handle = createMemoryEraseHandler({
  mem0,
  readInternalSecret: () => readSecret("MEM0_ERASE_SECRET_ARN"),
  readServiceKey: () => readSecret("SUPABASE_SERVICE_KEY_SECRET_ARN"),
  supabaseUrl: process.env.SUPABASE_URL,
  fetchImpl: fetch,
});

export const handler = (event, context) => handle(event, context);
