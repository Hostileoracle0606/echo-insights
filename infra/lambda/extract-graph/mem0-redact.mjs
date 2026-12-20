// The Mem0 routes' only database access (backfill and search; the extraction handler in core.mjs has
// none, LM-94). Supabase REST as the signed-in user (their token, RLS), READ ONLY, and limited to the
// STABLE functions below, the same rule as close-session's client (PR #60): there is no way to read a
// table or write anything through it.
//
//   redact_forgotten_text   backfill: forgotten names out of what is added to Mem0 (as extraction).
//   redact_suppressed_text  search: removed AND forgotten names out of what recall returns (PR #60's
//                           brief matcher), so Mem0 never feeds a removed or forgotten person back.
//   mem0_recall_blocked     search: true while a forget or account erasure of the caller's Mem0 store is
//                           queued or running; recall from Mem0 is off until it has finished.
export const mem0ReadOnlyFunctions = Object.freeze(
  new Set(["redact_forgotten_text", "redact_suppressed_text", "mem0_recall_blocked"]),
);

// Joins the texts for one call: a control character is a gap to the database's matcher, so no name
// spans two of them. Taken out of each first.
const redactionSeparator = "\u0001";

export async function callReadOnly({ supabaseUrl, publishableKey, authorization, fetchImpl, name, body }) {
  if (!mem0ReadOnlyFunctions.has(name)) throw new Error(`function ${name} is not allowed`);
  const response = await fetchImpl(new URL(`/rest/v1/rpc/${name}`, supabaseUrl), {
    method: "POST",
    headers: {
      accept: "application/json",
      "content-type": "application/json",
      apikey: publishableKey,
      authorization,
    },
    body: JSON.stringify(body ?? {}),
    signal: AbortSignal.timeout(5000),
  });
  if (!response.ok) throw new Error(`${name} unavailable`);
  return response.json();
}

/**
 * [texts] with every forgotten name (or, with rpc redact_suppressed_text, every removed or forgotten
 * name) replaced by "someone", through one call as the user. Same length and order back. Throws on any
 * failure: callers fail closed.
 */
export async function redactTexts({
  supabaseUrl,
  publishableKey,
  authorization,
  fetchImpl,
  texts: input,
  rpc = "redact_forgotten_text",
}) {
  if (input.length === 0) return [];
  const texts = input.map((text) => String(text ?? "").replaceAll(redactionSeparator, ""));
  const out = await callReadOnly({
    supabaseUrl,
    publishableKey,
    authorization,
    fetchImpl,
    name: rpc,
    body: { p_text: texts.join(redactionSeparator) },
  });
  if (typeof out !== "string") throw new Error("redaction malformed");
  const parts = out.split(redactionSeparator);
  if (parts.length !== texts.length) throw new Error("redaction misaligned");
  return parts;
}
