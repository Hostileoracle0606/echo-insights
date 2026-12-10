import { test } from 'node:test';
import assert from 'node:assert/strict';
import { briefText, embedNotebook, retrieveRequest, retrievedItems, userState } from './probe.mjs';

const state = {
  entities: {
    northwind: { id: 'northwind', name: 'Northwind', description: 'Where the user works.' },
    priya: { id: 'priya', name: 'Priya', description: '' },
  },
  relations: {
    'user__might_leave__northwind': { id: 'user__might_leave__northwind', source: 'user', target: 'northwind', label: 'might leave', supersededAt: '2026-11-18T10:00:00Z' },
    'user__decided_to_stay_at__northwind': { id: 'user__decided_to_stay_at__northwind', source: 'user', target: 'northwind', label: 'decided to stay at' },
  },
};

test('retrieved items keep the service order, carry active relation text only, and say the path is combined', () => {
  const items = retrievedItems(state, ['northwind', 'priya', 'gone']);
  assert.deepEqual(items.map((i) => [i.name, i.path]), [['Northwind', 'combined'], ['Priya', 'combined']]);
  assert.match(items[0].text, /Where the user works\./);
  assert.match(items[0].text, /decided to stay at/);
  assert.doesNotMatch(items[0].text, /might leave/, 'a superseded relation is not current memory');
});

test('briefText joins every string in the saved brief', () => {
  assert.equal(briefText({ openingLine: 'Hi again.', focus: ['Northwind', 'the commute'], n: 3 }), 'Hi again.\nNorthwind\nthe commute');
  assert.equal(briefText(null), null);
});

test('embedNotebook retries a 5xx (the edge runtime cancels a cold model load at its CPU limit)', async () => {
  const statuses = [502, 200];
  const calls = [];
  const waits = [];
  await embedNotebook({
    url: 'http://127.0.0.1:55321', secret: 's', notebookId: 'nb',
    fetchImpl: async (url, init) => {
      calls.push(init.headers['x-internal-secret']);
      const status = statuses.shift();
      return new Response(JSON.stringify(status === 200 ? { ok: true, embedded: 1, remaining: 0, pruned: 0 } : { error: 'x' }), { status });
    },
    sleep: async (ms) => { waits.push(ms); },
  });
  assert.deepEqual(calls, ['s', 's']);
  assert.deepEqual(waits, [2000]);
});

test('embedNotebook waits for all batches before retrieval can start', async () => {
  const batches = [42, 32, 22, 12, 2, 0];
  const result = await embedNotebook({
    url: 'http://127.0.0.1:55321', secret: 's', notebookId: 'nb',
    fetchImpl: async () => Response.json({ ok: true, embedded: 10, remaining: batches.shift(), pruned: 0 }),
    sleep: async () => {},
  });
  assert.equal(result.remaining, 0);
});

test('embedNotebook rejects an unconfirmed completion', async () => {
  await assert.rejects(embedNotebook({
    url: 'http://127.0.0.1:55321', secret: 's', notebookId: 'nb',
    fetchImpl: async () => Response.json({ ok: true }),
    sleep: async () => {},
  }), /missing or invalid remaining/);
});

test('embedNotebook fails loudly after 6 attempts (local CPU-limit 546s recover), or at once on ok:false', async () => {
  let n = 0;
  await assert.rejects(embedNotebook({ url: 'http://x', secret: 's', notebookId: 'nb',
    fetchImpl: async () => { n += 1; return new Response('{}', { status: 502 }); }, sleep: async () => {} }), /embed-entities → 502/);
  assert.equal(n, 6);
  await assert.rejects(embedNotebook({ url: 'http://x', secret: 's', notebookId: 'nb',
    fetchImpl: async () => new Response('{"ok":false,"stage":"notebook"}', { status: 200 }), sleep: async () => {} }), /notebook/);
});

test('retrieved items carry superseded relations separately as history, never as current text', () => {
  const [northwind] = retrievedItems(state, ['northwind']);
  assert.equal(northwind.history, 'user might leave Northwind');
  assert.doesNotMatch(northwind.text, /might leave/);
});

test('retrieved background items are flagged as background', () => {
  const withBg = { ...state, entities: { ...state.entities, 'bg-jupiter': { id: 'bg-jupiter', name: 'Jupiter', description: 'Gas giant.' } } };
  const items = retrievedItems(withBg, ['bg-jupiter', 'northwind']);
  assert.deepEqual(items.map((i) => [i.name, i.background]), [['Jupiter', true], ['Northwind', false]]);
});

test('userState: the merged user graph is current memory; superseded relations come from the session notebooks', () => {
  const graph = {
    entities: [{ id: 'northwind', name: 'Northwind', description: 'Where the user works.' }, { id: 'priya', name: 'Priya', description: null }],
    relations: [{ id: 'user__decided_to_stay_at__northwind', source: 'user', target: 'northwind', label: 'decided to stay at' }],
  };
  const merged = userState(graph, [state, { relations: {
    'user__decided_to_stay_at__northwind': { ...state.relations['user__decided_to_stay_at__northwind'], supersededAt: '2026-11-17T00:00:00Z' },
  } }]);
  const [item] = retrievedItems(merged, ['northwind']);
  assert.match(item.text, /decided to stay at/, 'active in the user graph stays current even if an older session superseded it');
  assert.match(item.history, /might leave/);
  assert.equal(merged.entities.priya.description, '');
});

test('retrieveRequest: user scope sends no graph (the server reads the user\'s own); notebook scope sends the state', () => {
  assert.deepEqual(retrieveRequest({ scope: 'user', notebookId: 'nb', query: 'q', state }), { scope: 'user', notebookId: 'nb', query: 'q' });
  const legacy = retrieveRequest({ scope: 'notebook', notebookId: 'nb', query: 'q', state });
  assert.equal(legacy.scope, 'notebook');
  assert.deepEqual(Object.keys(legacy.state), ['entities', 'relations', 'entries']);
  assert.throws(() => retrieveRequest({ scope: 'all', notebookId: 'nb', query: 'q', state }), /scope/);
});
