import assert from "node:assert/strict";
import test from "node:test";

import { createMem0Memory } from "../lambda/extract-graph/mem0.mjs";

// Fake Memory with mem0ai's entity store: rows { id, payload: { data, linkedMemoryIds, user_id } }.
// delete(id) mimics _removeMemoryFromEntityStore only when `selfClean` is true (Mem0's own best-effort cleanup).
function fakeMemory({ memories = [], entities = [], selfClean = false, entityStore = true } = {}) {
  const mems = memories.map((m, i) => ({ id: `m${i}`, ...m }));
  const ents = entities.map((e, i) => ({ id: `e${i}`, ...e }));
  const memory = {
    mems,
    ents,
    getAll: async ({ filters, topK = 20 }) => ({ results: mems.filter((r) => r.user_id === filters.user_id).slice(0, topK) }),
    delete: async (id) => {
      mems.splice(mems.findIndex((r) => r.id === id), 1);
      if (!selfClean) return;
      for (const e of [...ents]) {
        const linked = e.payload.linkedMemoryIds;
        if (!linked.includes(id)) continue;
        e.payload.linkedMemoryIds = linked.filter((x) => x !== id);
        if (!e.payload.linkedMemoryIds.length) ents.splice(ents.indexOf(e), 1);
      }
    },
    deleteAll: async ({ userId }) => {
      for (let i = mems.length - 1; i >= 0; i--) if (mems[i].user_id === userId) mems.splice(i, 1);
    },
  };
  if (entityStore) {
    memory.getEntityStore = async () => ({
      list: async (filters, topK) => {
        const rows = ents.filter((e) => e.payload.user_id === filters.user_id).slice(0, topK);
        return [rows, rows.length];
      },
      delete: async (id) => {
        ents.splice(ents.findIndex((e) => e.id === id), 1);
      },
    });
  }
  return memory;
}

const mem = (user_id, memory, metadata = {}) => ({ user_id, memory, metadata });
const ent = (user_id, data, linkedMemoryIds) => ({ payload: { user_id, data, linkedMemoryIds } });
const names = (memory) => memory.ents.map((e) => e.payload.data);

test("deleteNotebook removes entity rows linked only to the deleted memories", async () => {
  const memory = fakeMemory({
    memories: [mem("u1", "Ana likes tea", { notebookId: "nb1" }), mem("u1", "Bo likes jam", { notebookId: "nb2" })],
    entities: [ent("u1", "Ana", ["m0"]), ent("u1", "Bo", ["m1"]), ent("u1", "tea and jam", ["m0", "m1"]), ent("u2", "Ana", ["m0"])],
  });
  await createMem0Memory({ memory }).deleteNotebook({ userId: "u1", notebookId: "nb1" });
  // "tea and jam" is still linked to a surviving memory; u2's rows are never touched.
  assert.deepEqual(names(memory), ["Bo", "tea and jam", "Ana"]);
});

test("deleteEntry sweeps entity rows even when nothing matched (retry after a half-finished erasure)", async () => {
  const memory = fakeMemory({
    memories: [mem("u1", "Bo likes jam", { entryId: "e2" })],
    entities: [ent("u1", "Ana", ["gone"]), ent("u1", "Bo", ["m0"]), ent("u1", "empty", [])],
  });
  const n = await createMem0Memory({ memory }).deleteEntry({ userId: "u1", entryId: "e1" });
  assert.equal(n, 0);
  assert.deepEqual(names(memory), ["Bo"]);
});

test("when Mem0 already unlinked the entities the sweep leaves live rows alone", async () => {
  const memory = fakeMemory({
    selfClean: true,
    memories: [mem("u1", "a", { entryId: "e1" }), mem("u1", "b", { entryId: "e2" })],
    entities: [ent("u1", "Ana", ["m0"]), ent("u1", "shared", ["m0", "m1"])],
  });
  await createMem0Memory({ memory }).deleteEntry({ userId: "u1", entryId: "e1" });
  assert.deepEqual(names(memory), ["shared"]);
  assert.deepEqual(memory.ents[0].payload.linkedMemoryIds, ["m1"]);
});

test("forgetPerson removes the name from the entity list", async () => {
  const memory = fakeMemory({
    memories: [mem("u1", "Person-7 moved to Oslo"), mem("u1", "Likes tea")],
    entities: [ent("u1", "Person-7", ["m0"]), ent("u1", "Oslo", ["m0"]), ent("u1", "tea", ["m1"])],
  });
  await createMem0Memory({ memory }).forgetPerson({ userId: "u1", standIn: "person-7" });
  assert.deepEqual(names(memory), ["tea"]);
});

test("forgetUser clears every entity row of the user, whatever it links to, and only theirs", async () => {
  const memory = fakeMemory({
    memories: [mem("u1", "a"), mem("u2", "b")],
    entities: [ent("u1", "Ana", ["m0"]), ent("u1", "stale", ["lost"]), ent("u2", "Bo", ["m1"])],
  });
  await createMem0Memory({ memory }).forgetUser({ userId: "u1" });
  assert.deepEqual(memory.mems.map((m) => m.user_id), ["u2"]);
  assert.deepEqual(names(memory), ["Bo"]);
});

test("entity lists larger than one page are fully cleared", async () => {
  const entities = Array.from({ length: 1200 }, (_, i) => ent("u1", `n${i}`, [`x${i}`]));
  const memory = fakeMemory({ entities });
  await createMem0Memory({ memory }).forgetUser({ userId: "u1" });
  assert.equal(memory.ents.length, 0);
});

test("a Memory without an entity store still erases its memories", async () => {
  const memory = fakeMemory({ memories: [mem("u1", "a", { entryId: "e1" })], entityStore: false });
  const mem0 = createMem0Memory({ memory });
  assert.equal(await mem0.deleteEntry({ userId: "u1", entryId: "e1" }), 1);
  await mem0.forgetUser({ userId: "u1" });
});

test("an entity store failure surfaces so the erasure is retried", async () => {
  const memory = fakeMemory({ memories: [mem("u1", "a")] });
  memory.getEntityStore = async () => {
    throw new Error("db down");
  };
  await assert.rejects(createMem0Memory({ memory }).forgetUser({ userId: "u1" }), /db down/);
});

test("existingEntryIds lists the entry ids the user already has", async () => {
  const memory = fakeMemory({ memories: [mem("u1", "a", { entryId: "e1" }), mem("u1", "b"), mem("u2", "c", { entryId: "e9" })] });
  const ids = await createMem0Memory({ memory }).existingEntryIds({ userId: "u1" });
  assert.deepEqual([...ids], ["e1"]);
});
