import assert from "node:assert/strict";
import test from "node:test";

import { createMem0Memory } from "../lambda/extract-graph/mem0.mjs";

// A fake with mem0ai's add/getAll/delete/deleteAll shape: getAll honours topK and filters by user_id.
function fakeMemory(rows = []) {
  const store = rows.map((r, i) => ({ id: `m${i}`, ...r }));
  return {
    store,
    added: [],
    add: async function (messages, options) {
      this.added.push({ messages, options });
    },
    getAll: async ({ filters, topK = 20 }) => ({
      results: store.filter((r) => r.user_id === filters.user_id).slice(0, topK),
    }),
    delete: async (id) => {
      store.splice(store.findIndex((r) => r.id === id), 1);
    },
    deleteAll: async function ({ userId }) {
      for (let i = store.length - 1; i >= 0; i--) if (store[i].user_id === userId) store.splice(i, 1);
    },
  };
}

const row = (user_id, memory, metadata = {}) => ({ user_id, memory, metadata });

test("addTurn stores notebookId and entryId in metadata", async () => {
  const memory = fakeMemory();
  const mem0 = createMem0Memory({ memory });
  await mem0.addTurn({ userId: "u1", text: "hi", spokenAt: "2026-01-02T10:00:00Z", notebookId: "nb1", entryId: "e1" });
  await mem0.addTurn({ userId: "u1", text: "hi again", spokenAt: "2026-01-03", turnId: "t9" });
  await mem0.addTurn({ userId: "u1", text: "old call", spokenAt: "2026-01-04" });
  assert.deepEqual(memory.added[0].options.metadata, { date: "2026-01-02", notebookId: "nb1", entryId: "e1" });
  assert.deepEqual(memory.added[1].options.metadata, { date: "2026-01-03", entryId: "t9" });
  assert.deepEqual(memory.added[2].options.metadata, { date: "2026-01-04" });
});

test("deleteNotebook removes only that user's memories from that notebook", async () => {
  const memory = fakeMemory([
    row("u1", "a", { notebookId: "nb1" }),
    row("u1", "b", { notebookId: "nb2" }),
    row("u1", "untagged"),
    row("u2", "c", { notebookId: "nb1" }),
  ]);
  const n = await createMem0Memory({ memory }).deleteNotebook({ userId: "u1", notebookId: "nb1" });
  assert.equal(n, 1);
  assert.deepEqual(memory.store.map((r) => r.memory), ["b", "untagged", "c"]);
});

test("deleteNotebook and deleteEntry do nothing without ids", async () => {
  const memory = fakeMemory([row("u1", "a", { notebookId: "nb1", entryId: "e1" })]);
  const mem0 = createMem0Memory({ memory });
  assert.equal(await mem0.deleteNotebook({ userId: "u1" }), 0);
  assert.equal(await mem0.deleteNotebook({ notebookId: "nb1" }), 0);
  assert.equal(await mem0.deleteEntry({ userId: "u1", entryId: "e1" }), 1);
  assert.equal(memory.store.length, 0);
});

test("forgetPerson deletes every memory containing the stand-in, case-insensitively, for that user only", async () => {
  const memory = fakeMemory([
    row("u1", "User met Person_7 for lunch"),
    row("u1", "person_7 moved to Austin"),
    row("u1", "User likes hiking"),
    row("u2", "User met Person_7 too"),
  ]);
  const n = await createMem0Memory({ memory }).forgetPerson({ userId: "u1", standIn: "PERSON_7" });
  assert.equal(n, 2);
  assert.deepEqual(memory.store.map((r) => r.memory), ["User likes hiking", "User met Person_7 too"]);
});

test("forgetPerson refuses an empty or one-letter name", async () => {
  const memory = fakeMemory([row("u1", "a b c")]);
  const mem0 = createMem0Memory({ memory });
  assert.equal(await mem0.forgetPerson({ userId: "u1", standIn: "" }), 0);
  assert.equal(await mem0.forgetPerson({ userId: "u1", standIn: " a " }), 0);
  assert.equal(memory.store.length, 1);
});

test("forgetPerson finds memories beyond the first page", async () => {
  const rows = Array.from({ length: 1300 }, (_, i) => row("u1", i % 2 ? `likes Zed ${i}` : `neutral ${i}`));
  const memory = fakeMemory(rows);
  const n = await createMem0Memory({ memory }).forgetPerson({ userId: "u1", standIn: "zed" });
  assert.equal(n, 650);
  assert.ok(memory.store.every((r) => !/zed/i.test(r.memory)));
});

test("forgetUser deletes all of one user and exportUser lists a user's memories", async () => {
  const memory = fakeMemory([row("u1", "a", { date: "2026-01-01" }), row("u2", "b")]);
  const mem0 = createMem0Memory({ memory });
  assert.deepEqual(await mem0.exportUser({ userId: "u1" }), [{ id: "m0", memory: "a", metadata: { date: "2026-01-01" } }]);
  await mem0.forgetUser({ userId: "u1" });
  assert.deepEqual(memory.store.map((r) => r.memory), ["b"]);
});
