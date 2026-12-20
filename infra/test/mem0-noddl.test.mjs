import assert from "node:assert/strict";
import test from "node:test";

import { installNoDdlInit } from "../lambda/extract-graph/mem0.mjs";

// mem0ai's real PGVector class, with a fake pg client that records every statement.
function fakePg(statements) {
  class Client {
    constructor(config) {
      this.config = config;
    }
    async connect() {
      statements.push("CONNECT");
    }
    async query(sql, values) {
      statements.push(String(sql).replace(/\s+/g, " ").trim());
      return { rows: [{ id: "m1", distance: 0.1, payload: { user_id: values?.[2], data: "User has 38 coins" } }] };
    }
  }
  return async () => ({ default: { Client } });
}

test("mem0ai's start-up DDL is skipped: the store only connects, and search still runs its SELECT", async () => {
  const { PGVector } = await import("mem0ai/oss");
  const statements = [];
  installNoDdlInit(PGVector, fakePg(statements));
  const store = new PGVector({
    connectionString: "postgres://mem0_ro@db/postgres",
    collectionName: "mem0_memories",
    embeddingModelDims: 768,
    dimension: 768,
  });
  await store.initialize();
  assert.deepEqual(statements, ["CONNECT"], "no CREATE EXTENSION / CREATE TABLE / listCols at start");
  assert.equal(store.client.config.connectionString, "postgres://mem0_ro@db/postgres");

  const hits = await store.search([0.1, 0.2], 5, { user_id: "u1" });
  assert.equal(hits[0].payload.data, "User has 38 coins");
  assert.ok(statements.every((s) => s === "CONNECT" || /^SELECT /.test(s)), statements.join("\n"));
  assert.ok(!statements.some((s) => /\b(CREATE|ALTER|DROP|INSERT|UPDATE|DELETE)\b/i.test(s)));
});
