/**
 * Lumen's answer as production makes it, in two real calls: Gemini (production Live prompt, memory tool
 * declared) calls the tool itself, and the retrieval goes back as that call's response. Replaying a
 * fabricated tool call (eval/stages/tracks/e2e.ts answer) is now rejected by the API (missing
 * thought_signature), so the model's own call part, signature included, is sent back unchanged.
 */
import { MEMORY_TOOL, productionAnswerPrompt } from "../stages/tracks/answer-prompt.mjs";

const URL = "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent";

export async function answerWithTool({ question, retrieve, geminiKey, fetchImpl }: {
  question: string;
  /** What the memory tool returns to the model; `context` is what the scorer searches (defaults to the whole reply). */
  retrieve: (query: string) => Promise<Record<string, unknown> & { context?: string }>;
  geminiKey: string;
  fetchImpl: any;
}) {
  const call = async (contents: unknown[], forceTool: boolean) => {
    await fetchImpl.pace?.();
    const r = await fetchImpl(URL, {
      method: "POST",
      headers: { "content-type": "application/json", "x-goog-api-key": geminiKey },
      body: JSON.stringify({
        systemInstruction: { parts: [{ text: productionAnswerPrompt().text }] },
        tools: [{ functionDeclarations: [MEMORY_TOOL] }],
        ...(forceTool ? { toolConfig: { functionCallingConfig: { mode: "ANY", allowedFunctionNames: [MEMORY_TOOL.name] } } } : {}),
        contents,
        generationConfig: { maxOutputTokens: 400 },
      }),
      signal: AbortSignal.timeout(60_000),
    });
    const body: any = await r.json().catch(() => ({}));
    if (!r.ok) throw new Error(`answer → ${r.status} ${body?.error?.message?.slice(0, 120) ?? ""}`);
    return body.candidates?.[0]?.content?.parts ?? [];
  };
  const user = { role: "user", parts: [{ text: question }] };
  const first = await call([user], true);
  const fc = first.find((p: any) => p.functionCall);
  if (!fc) throw new Error("answer: the model made no memory call");
  const query = String(fc.functionCall.args?.query ?? fc.functionCall.args?.question ?? question);
  const response = await retrieve(query);
  const context = typeof response.context === "string" && Object.keys(response).every((k) => k === "context" || k === "quotes")
    ? response.context : JSON.stringify(response);
  const second = await call([user, { role: "model", parts: first },
    { role: "user", parts: [{ functionResponse: { name: MEMORY_TOOL.name, response } }] }], false);
  return { text: second.map((p: any) => p.text ?? "").join("").trim(), query, context };
}
