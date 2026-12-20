// Builds the Mem0 memory for a Lambda, once per warm container, and only when MEM0_ENABLED=true.
// Shared by the extraction Lambda (index.mjs, shadow writes) and the recall route (memory-search-index.mjs).
//
// Storage (MP-02): mem0ai's PGVector store has no `schema` option; it creates `mem0_memories` and
// `memory_migrations` with unqualified names (and looks for existing tables only in `public`), so the schema is
// chosen by the connecting role's search_path. Connect as a dedicated role whose search_path is
// `mem0, extensions` (ALTER ROLE mem0_app SET search_path = mem0, extensions), which owns the `mem0` schema and
// has no access to anon/authenticated. The tables then land in `mem0` and stay out of PostgREST's exposed
// schemas. `extensions` keeps the pgvector type resolvable. Role-level search_path (not a `?options=` startup
// parameter) is used because Supabase's pooler rejects startup options.

// First, before anything can load mem0ai: telemetry off and the console guarded (mem0-guard.mjs).
import "./mem0-guard.mjs";
import { createMem0FromConfig, createMem0Memory } from "./mem0.mjs";

process.env.MEM0_TELEMETRY = "false";

export function isMem0Enabled(env = process.env) {
  return String(env.MEM0_ENABLED ?? "").trim().toLowerCase() === "true";
}

/**
 * Returns null when disabled. Otherwise an object with the createMem0Memory surface whose real
 * Mem0 is built on first use and reused; a failed build is retried on the next call.
 */
export function createLazyMem0({ enabled, readGeminiKey, readConnectionString, build = createMem0FromConfig, wrap = createMem0Memory }) {
  if (!enabled) return null;
  let pending = null;
  const get = () => {
    if (!pending) {
      pending = (async () => {
        const [geminiKey, connectionString] = await Promise.all([readGeminiKey(), readConnectionString()]);
        if (!geminiKey?.trim() || !connectionString?.trim()) throw new Error("Mem0 credentials are unavailable");
        return wrap({ memory: await build({ geminiKey: geminiKey.trim(), connectionString: connectionString.trim() }) });
      })().catch((error) => {
        pending = null;
        throw error;
      });
    }
    return pending;
  };
  return {
    addTurn: async (args) => (await get()).addTurn(args),
    search: async (args) => (await get()).search(args),
    forgetUser: async (args) => (await get()).forgetUser(args),
    deleteNotebook: async (args) => (await get()).deleteNotebook(args),
    deleteEntry: async (args) => (await get()).deleteEntry(args),
    existingEntryIds: async (args) => (await get()).existingEntryIds(args),
    exportUser: async (args) => (await get()).exportUser(args),
  };
}
