import { GetSecretValueCommand, SecretsManagerClient } from "@aws-sdk/client-secrets-manager";

import { authorizedUserId } from "./core.mjs";
import { createMem0ExportHandler, createMem0SearchHandler, routeMemoryRead } from "./mem0.mjs";
import { createLazyMem0, isMem0Enabled } from "./mem0-runtime.mjs";

// POST /v1/memory/search: the caller's own Mem0 memories (MP-03), and GET /v1/memory/export: all of them
// for the privacy export (MP-04). Read-only role (mem0_ro). Off (503) unless MEM0_ENABLED=true.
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

const disabled = {
  search: async () => {
    throw new Error("Mem0 is disabled");
  },
  exportUser: async () => {
    throw new Error("Mem0 is disabled");
  },
};

const search = createMem0SearchHandler({
  mem0: mem0 ?? disabled,
  authorizedUserId,
  supabaseUrl: process.env.SUPABASE_URL,
  publishableKey: process.env.SUPABASE_PUBLISHABLE_KEY,
  fetchImpl: fetch,
});

const handle = routeMemoryRead({
  search,
  exportAll: createMem0ExportHandler({ mem0: mem0 ?? disabled, authorizedUserId }),
});

export const handler = (event) => handle(event);
