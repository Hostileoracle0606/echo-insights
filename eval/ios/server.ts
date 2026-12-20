/**
 * Local stand-ins for what the iOS app reaches in production, so the Dart harness
 * (test/eval/ios_longmemeval_test.dart) can run the app's own memory code end to end:
 *
 *   POST   /v1/notebooks/:id/extractions  the extract-graph Lambda behind its authorizer (as API Gateway)
 *   POST   /eval/user                      a throwaway user on the local stack → { id, token }
 *   POST   /eval/embed  { notebookId }     embed-entities (production runs it in the background)
 *   DELETE /eval/user/:id                  delete that user
 *   POST   /v1/memory/search  { query }    with --mem0: the user's Mem0 memories (Lambda mem0.mjs)
 *
 *   npx vite-node --config eval/memory/vite.config.ts eval/ios/server.ts -- --port 8787 [--budget 600] [--mem0]
 *
 * --mem0 also adds every newly extracted turn to Mem0 (open source, Gemini, the local Postgres via
 * pgvector, table mem0_memories), as the Lambda would with its mem0 dependency. Needs DB_URL.
 *
 * Local Supabase only (localStack refuses anything else). Gemini calls are capped by --budget.
 */
import { createServer } from "node:http";
import { createSupabaseAuthorizer } from "../../infra/lambda/supabase-authorizer/core.mjs";
import { authorizedUserId, createExtractGraphHandler } from "../../infra/lambda/extract-graph/core.mjs";
import { createMem0FromConfig, createMem0Memory, createMem0SearchHandler } from "../../infra/lambda/extract-graph/mem0.mjs";
import { gatewayInvoke, memoryClaimStore } from "../privacy/probes/lambdas.mjs";
import { createBudget, providerFetch } from "../memory/budget.mjs";
import { embedNotebook } from "../memory/probe.mjs";
import { PROVIDER_HOSTS } from "../memory/replay";
import { localStack } from "../memory/stack.mjs";

const args = process.argv.slice(2);
const flag = (n: string) => { const i = args.indexOf(n); return i >= 0 ? args[i + 1] : undefined; };
const env = process.env;
const stack = localStack(env);
if (!stack) throw new Error("local Supabase env missing (SUPABASE_URL, keys, JWT secret)");
const fetchImpl = providerFetch({ budget: createBudget(Number(flag("--budget") ?? 600)), providerHosts: PROVIDER_HOSTS,
  supabaseUrl: stack.url, minIntervalMs: 300 });
const deps = { supabaseUrl: stack.url, publishableKey: stack.anonKey, fetchImpl, getPermanentCredential: async () => env.GEMINI_API_KEY!.trim() };
const authorize = createSupabaseAuthorizer(deps);
const mem0 = args.includes("--mem0")
  ? createMem0Memory({ memory: await createMem0FromConfig({ geminiKey: env.GEMINI_API_KEY!.trim(), connectionString: env.DB_URL! }) })
  : null;
const extract = createExtractGraphHandler({ ...deps, ...memoryClaimStore(), sleep: async () => {}, mem0 });
const mem0Search = mem0 ? createMem0SearchHandler({ mem0, authorizedUserId }) : null;

const read = async (req: any) => { let s = ""; for await (const c of req) s += c; return s; };

createServer(async (req, res) => {
  const send = (status: number, body: unknown) => { res.writeHead(status, { "content-type": "application/json" }); res.end(typeof body === "string" ? body : JSON.stringify(body)); };
  try {
    const url = new URL(req.url!, "http://x");
    const body = await read(req);
    const m = /^\/v1\/notebooks\/([^/]+)\/extractions$/.exec(url.pathname);
    if (req.method === "POST" && m) {
      const r = await gatewayInvoke({ authorize, handler: extract, event: {
        headers: { authorization: String(req.headers.authorization ?? "") },
        pathParameters: { notebookId: decodeURIComponent(m[1]) }, requestContext: {}, body } });
      return send(r.statusCode, r.body ?? "");
    }
    if (req.method === "POST" && url.pathname === "/v1/memory/search" && mem0Search) {
      const r = await gatewayInvoke({ authorize, handler: mem0Search, event: {
        headers: { authorization: String(req.headers.authorization ?? "") }, pathParameters: {}, requestContext: {}, body } });
      return send(r.statusCode, r.body ?? "");
    }
    if (req.method === "DELETE" && url.pathname.startsWith("/eval/user/") && mem0) await mem0.forgetUser({ userId: url.pathname.split("/").pop()! });
    // A fresh stack per call: its admin token is minted once and lasts an hour.
    if (req.method === "POST" && url.pathname === "/eval/user") return send(200, await localStack(env)!.createUser([]));
    if (req.method === "DELETE" && url.pathname.startsWith("/eval/user/")) { await localStack(env)!.deleteUser(url.pathname.split("/").pop()!); return send(200, {}); }
    if (req.method === "POST" && url.pathname === "/eval/embed") {
      await embedNotebook({ url: stack.url, secret: env.EMBED_INTERNAL_SECRET, notebookId: JSON.parse(body).notebookId });
      return send(200, {});
    }
    send(404, { code: "notFound" });
  } catch (e) {
    send(500, { code: "evalServer", message: (e as Error).message });
  }
}).listen(Number(flag("--port") ?? 8787), "127.0.0.1", () => console.log(`ios eval server on ${flag("--port") ?? 8787}`));
