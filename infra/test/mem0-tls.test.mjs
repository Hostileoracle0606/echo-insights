import assert from "node:assert/strict";
import { X509Certificate } from "node:crypto";
import test from "node:test";

import pg from "pg";

import { installNoDdlInit } from "../lambda/extract-graph/mem0.mjs";
import { SUPABASE_ROOT_CAS, verifiedPgConfig } from "../lambda/extract-graph/mem0-tls.mjs";

const HOST = "aws-1-ca-central-1.pooler.supabase.com";
const url = (query = "") => `postgresql://mem0_app.ref:pw@${HOST}:5432/postgres${query}`;

// What pg really uses, after it has merged the connection string over the options.
const effectiveSsl = (connectionString) => new pg.Client(verifiedPgConfig(connectionString)).connectionParameters.ssl;

for (const query of ["", "?sslmode=require", "?uselibpqcompat=true&sslmode=require", "?sslmode=no-verify", "?sslmode=disable", "?ssl=0"]) {
  test(`the server certificate is verified whatever the secret says: "${query}"`, () => {
    const ssl = effectiveSsl(url(query));
    assert.equal(ssl.rejectUnauthorized, true);
    assert.deepEqual(ssl.ca, SUPABASE_ROOT_CAS);
    assert.equal(ssl.checkServerIdentity, undefined, "the host name check stays on");
  });
}

test("the rest of the connection string is kept", () => {
  const { connectionParameters: p } = new pg.Client(
    verifiedPgConfig(`postgresql://mem0_app.ref:p%40w@${HOST}:5432/postgres?sslmode=require&application_name=mem0`));
  assert.deepEqual([p.user, p.password, p.host, p.port, p.database, p.application_name],
    ["mem0_app.ref", "p@w", HOST, 5432, "postgres", "mem0"]);
});

test("only a database on this machine may connect without TLS", () => {
  for (const host of ["127.0.0.1", "localhost", "[::1]"]) {
    assert.equal(verifiedPgConfig(`postgresql://postgres:postgres@${host}:54322/postgres`).ssl, false);
  }
  for (const host of ["localhost.example.com", "127.0.0.1.example.com", "db"]) {
    assert.equal(verifiedPgConfig(`postgresql://u:p@${host}/postgres`).ssl.rejectUnauthorized, true);
  }
});

test("a malformed connection string is refused without repeating it", () => {
  assert.throws(() => verifiedPgConfig("postgresql://u:hunter2@:bad:/x"), (error) => {
    assert.ok(!JSON.stringify([error.message, error.input, String(error.cause ?? "")]).includes("hunter2"));
    return true;
  });
});

test("the bundled roots are Supabase's 2021 and 2025 roots", () => {
  assert.deepEqual(SUPABASE_ROOT_CAS.map((pem) => new X509Certificate(pem).fingerprint256), [
    "80:70:25:AD:50:D4:ED:21:9D:2C:9C:7D:29:9C:00:4F:82:4E:B0:0C:F7:F6:5A:FE:F6:07:D0:7B:72:E6:CA:FA",
    "5F:9B:77:95:1A:7A:A1:30:3F:9B:58:EE:A9:BF:A8:9E:35:8C:FD:C1:5F:97:86:FF:10:D4:93:0A:72:2C:9A:E2",
  ]);
});

test("the Mem0 store connects with the verified settings", async () => {
  const { PGVector } = await import("mem0ai/oss");
  let used;
  class Client {
    constructor(config) { used = config; }
    async connect() {}
  }
  installNoDdlInit(PGVector, async () => ({ default: { Client } }));
  await new PGVector({ connectionString: url("?uselibpqcompat=true&sslmode=require"), collectionName: "mem0_memories",
    embeddingModelDims: 768, dimension: 768 }).initialize();
  assert.deepEqual(used, verifiedPgConfig(url()));
});
