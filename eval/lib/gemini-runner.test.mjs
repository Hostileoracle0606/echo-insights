import assert from 'node:assert/strict';
import test from 'node:test';

import { createGeminiRunner } from './gemini-runner.mjs';

const ok = (body) => new Response(JSON.stringify(body), { status: 200 });

test('sends system, prompt and JSON schema, and returns the parsed JSON as output', async () => {
  const calls = [];
  const runner = createGeminiRunner({
    apiKey: 'k', model: 'gemini-2.5-flash',
    fetchImpl: async (url, init) => {
      calls.push({ url: String(url), init, body: JSON.parse(init.body) });
      return ok({ candidates: [{ content: { parts: [{ text: '{"turns":[{"text":"hi"}]}' }] } }] });
    },
  });
  const schema = { type: 'object', properties: { turns: { type: 'array' } }, required: ['turns'] };
  const { output } = await runner.run({ system: 'sys', prompt: 'p', schema });
  assert.deepEqual(output, { turns: [{ text: 'hi' }] });
  assert.match(calls[0].url, /models\/gemini-2\.5-flash:generateContent$/);
  assert.equal(new Headers(calls[0].init.headers).get('x-goog-api-key'), 'k');
  assert.ok(!calls[0].url.includes('k='), 'the key never goes in the URL');
  assert.equal(calls[0].body.systemInstruction.parts[0].text, 'sys');
  assert.equal(calls[0].body.contents[0].parts[0].text, 'p');
  assert.equal(calls[0].body.generationConfig.responseMimeType, 'application/json');
  assert.deepEqual(calls[0].body.generationConfig.responseJsonSchema, schema);
  assert.equal(runner.model, 'gemini-2.5-flash');
  assert.equal(runner.family, 'google');
});

test('a non-200 or unparsable reply throws, and a missing key refuses to start', async () => {
  const bad = createGeminiRunner({ apiKey: 'k', fetchImpl: async () => new Response('nope', { status: 429 }) });
  await assert.rejects(bad.run({ system: 's', prompt: 'p', schema: {} }), /429/);
  const junk = createGeminiRunner({ apiKey: 'k', fetchImpl: async () => ok({ candidates: [{ content: { parts: [{ text: 'not json' }] } }] }) });
  await assert.rejects(junk.run({ system: 's', prompt: 'p', schema: {} }), /JSON/);
  assert.throws(() => createGeminiRunner({ apiKey: '' }), /GEMINI_API_KEY/);
});

test('counts calls and stops at the budget', async () => {
  const runner = createGeminiRunner({ apiKey: 'k', budget: 1, fetchImpl: async () => ok({ candidates: [{ content: { parts: [{ text: '{}' }] } }] }) });
  await runner.run({ system: 's', prompt: 'p', schema: {} });
  assert.equal(runner.calls(), 1);
  await assert.rejects(runner.run({ system: 's', prompt: 'p', schema: {} }), /budget/);
});
