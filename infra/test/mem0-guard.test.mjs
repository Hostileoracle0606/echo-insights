import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import test from "node:test";

import { alreadySafeLine, installMem0Guard } from "../lambda/extract-graph/mem0-guard.mjs";
import { safeLog } from "../lambda/extract-graph/safe-log.mjs";

function fakeConsole() {
  const lines = [];
  const target = { log: (...args) => lines.push(args.map(String).join(" ")) };
  for (const level of ["error", "warn", "info", "debug"]) target[level] = (...args) => lines.push(args.map(String).join(" "));
  return { lines, target };
}

test("importing the Mem0 runtime turns telemetry off and guards the console before mem0ai can load", () => {
  // A fresh process: this file's own import of the guard must not make the check pass.
  const runtime = new URL("../lambda/extract-graph/mem0-runtime.mjs", import.meta.url).href;
  const out = execFileSync(process.execPath, ["--input-type=module", "-e", `
    const env = { ...process.env };
    delete env.MEM0_TELEMETRY;
    process.env = env;
    await import(${JSON.stringify(runtime)});
    process.stdout.write(JSON.stringify({ telemetry: process.env.MEM0_TELEMETRY, guarded: console.__mem0Guarded === true }));
  `], { encoding: "utf8", env: { ...process.env, MEM0_TELEMETRY: "true" } });
  assert.deepEqual(JSON.parse(out), { telemetry: "false", guarded: true });
});

test("a failed parse that mem0ai logs records the error class, never the note text", () => {
  const { lines, target } = fakeConsole();
  const env = {};
  installMem0Guard({ env, target });
  assert.equal(env.MEM0_TELEMETRY, "false");
  const reply = '{"memory": ["Dana Whitfield moved to Lisbon"';
  let error;
  try {
    JSON.parse(reply);
  } catch (e) {
    error = e;
  }
  // As mem0ai does at "Error parsing extraction response:" (and its other console.* calls).
  target.error("Error parsing extraction response:", error);
  target.warn(`could not parse ${reply}`);
  target.log({ memory: "Dana Whitfield moved to Lisbon" });
  target.info("Dana");
  target.debug(new TypeError(reply));
  const all = lines.join("\n");
  assert.doesNotMatch(all, /Dana|Lisbon|parsing/);
  assert.deepEqual(lines.map((l) => JSON.parse(l)), [
    { source: "mem0", event: "console", level: "error", errorClass: "SyntaxError" },
    { source: "mem0", event: "console", level: "warn", errorClass: "none" },
    { source: "mem0", event: "console", level: "log", errorClass: "none" },
    { source: "mem0", event: "console", level: "info", errorClass: "none" },
    { source: "mem0", event: "console", level: "debug", errorClass: "TypeError" },
  ]);
});

test("our own safeLog lines still get through the guard unchanged", () => {
  const { lines, target } = fakeConsole();
  installMem0Guard({ env: {}, target });
  safeLog("extract-graph", { event: "unhandled", errorClass: "Error", count: 2 }, target.log);
  assert.deepEqual(JSON.parse(lines[0]), { source: "extract-graph", event: "unhandled", errorClass: "Error", count: 2 });
  // A JSON line carrying prose is not a safeLog line.
  assert.equal(alreadySafeLine([JSON.stringify({ source: "x", note: "Dana moved" })]), null);
  assert.equal(alreadySafeLine(['{"source":"x","event":"Dana moved to Lisbon"}']), null);
});
