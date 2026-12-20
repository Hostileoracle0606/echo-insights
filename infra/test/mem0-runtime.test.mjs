import assert from "node:assert/strict";
import test from "node:test";

import { createLazyMem0, isMem0Enabled } from "../lambda/extract-graph/mem0-runtime.mjs";

test("Mem0 is off unless MEM0_ENABLED is exactly true", () => {
  assert.equal(isMem0Enabled({}), false);
  assert.equal(isMem0Enabled({ MEM0_ENABLED: "false" }), false);
  assert.equal(isMem0Enabled({ MEM0_ENABLED: "1" }), false);
  assert.equal(isMem0Enabled({ MEM0_ENABLED: "true" }), true);
  assert.equal(createLazyMem0({ enabled: false }), null);
});

test("builds Mem0 once per container and shares it", async () => {
  let builds = 0;
  const added = [];
  const mem0 = createLazyMem0({
    enabled: true,
    readGeminiKey: async () => " key ",
    readConnectionString: async () => " postgres://x ",
    build: async (config) => {
      builds += 1;
      assert.deepEqual(config, { geminiKey: "key", connectionString: "postgres://x" });
      return {};
    },
    wrap: () => ({ addTurn: async (a) => added.push(a), search: async () => ({ context: "", quotes: [] }), forgetUser: async () => {} }),
  });
  await Promise.all([mem0.addTurn({ userId: "u", text: "a" }), mem0.search({ userId: "u", query: "q" }), mem0.addTurn({ userId: "u", text: "b" })]);
  assert.equal(builds, 1);
  assert.equal(added.length, 2);
});

test("a failed build is retried on the next call", async () => {
  let builds = 0;
  const mem0 = createLazyMem0({
    enabled: true,
    readGeminiKey: async () => "k",
    readConnectionString: async () => "c",
    build: async () => {
      builds += 1;
      if (builds === 1) throw new Error("down");
      return {};
    },
    wrap: () => ({ addTurn: async () => "ok" }),
  });
  await assert.rejects(mem0.addTurn({}), /down/);
  assert.equal(await mem0.addTurn({}), "ok");
});

test("missing credentials reject without building", async () => {
  const mem0 = createLazyMem0({
    enabled: true,
    readGeminiKey: async () => "k",
    readConnectionString: async () => "",
    build: async () => assert.fail("must not build"),
  });
  await assert.rejects(mem0.search({}), /unavailable/);
});
