// Gemini as a writer for the anchor drafts (eval/anchor): same run({ system, prompt, schema }) -> { output }
// interface as the Claude and Codex plan runners, so write.mjs and the alias writer use it unchanged.
// Gemini is never a judge (eval/lib/roles.mjs), which is why it drafts the anchor wording.
// Paid key from GEMINI_API_KEY, sent in a header (never the URL), with a hard call budget.
const BASE = 'https://generativelanguage.googleapis.com/v1beta/models';

export function createGeminiRunner({ apiKey = process.env.GEMINI_API_KEY, model = 'gemini-2.5-flash', budget = Infinity, fetchImpl = fetch } = {}) {
  if (!apiKey) throw new Error('GEMINI_API_KEY is required for the Gemini writer');
  let used = 0;
  return {
    model,
    family: 'google',
    calls: () => used,
    async run({ system, prompt, schema }) {
      if (used >= budget) throw new Error(`Gemini call budget of ${budget} reached`);
      used += 1;
      const response = await fetchImpl(`${BASE}/${model}:generateContent`, {
        method: 'POST',
        headers: { 'content-type': 'application/json', 'x-goog-api-key': apiKey },
        body: JSON.stringify({
          systemInstruction: { parts: [{ text: system }] },
          contents: [{ role: 'user', parts: [{ text: prompt }] }],
          generationConfig: { responseMimeType: 'application/json', responseJsonSchema: schema, thinkingConfig: { thinkingBudget: 0 } },
        }),
        signal: AbortSignal.timeout(120_000),
      });
      if (!response.ok) throw new Error(`Gemini ${model} → ${response.status}`);
      const body = await response.json();
      const text = body?.candidates?.[0]?.content?.parts?.map((p) => p.text ?? '').join('') ?? '';
      try {
        return { output: JSON.parse(text) };
      } catch {
        throw new Error(`Gemini ${model} returned text that is not JSON`);
      }
    },
  };
}
