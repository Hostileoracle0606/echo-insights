// The gate is proven when each canary split fails data:check for its own reason and the clean one passes.
import assert from 'node:assert/strict';
import { cpSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { execFile } from 'node:child_process';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

import { FIXTURES_DIR, SMOKE_DIR, buildCanaries } from './build-canaries.mjs';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '../..');
const names = readdirSync(FIXTURES_DIR).sort();

// data:check writes card.json and diversity.json into the split dir, so run on copies.
const scratch = mkdtempSync(join(tmpdir(), 'canary-'));
cpSync(FIXTURES_DIR, scratch, { recursive: true });
const env = { ...process.env };
for (const k of ['JUDGE_MODEL', 'ALLOW_SAME_FAMILY_JUDGE', 'ALLOW_SAME_FAMILY_JUDGE_REASON']) delete env[k];

// Each run loads an embedding model, so run at most 3 at a time.
let active = 0;
const waiting = [];
const slot = () => new Promise((go) => { if (active < 3) { active += 1; go(); } else waiting.push(go); });
const release = () => { const next = waiting.shift(); if (next) next(); else active -= 1; };
const run = (args) => slot().then(() => new Promise((done) => {
  execFile('node', ['eval/data-check.mjs', ...args], { cwd: root, env, maxBuffer: 64 * 1024 * 1024 }, (err, stdout, stderr) => {
    release();
    done({ status: err ? err.code : 0, out: `${stdout}${stderr}` });
  });
}));

/** A previous version: the clean split plus a diversity report that already flagged `flagged`. */
function previousVersion(name, flagged) {
  const dir = join(scratch, `previous-${name}`);
  mkdirSync(dir);
  for (const f of ['manifest.json', 'worlds.jsonl']) cpSync(join(scratch, 'clean', f), join(dir, f));
  writeFileSync(join(dir, 'diversity.json'), JSON.stringify({ checks: flagged.map((n) => ({ name: n, flagged: true })) }));
  return dir;
}

function dataCheck(name, { previousFlagged, calibration = join(scratch, name, 'calibration.json') } = {}) {
  const previous = previousFlagged ? ['--previous', previousVersion(name, previousFlagged)] : [];
  return run(['--split-dir', join(scratch, name), '--reference', join(scratch, 'clean'), '--calibration', calibration, ...previous]);
}

// Start every run at once (each loads a model); the tests below await their own.
const results = Object.fromEntries(names.map((n) => [n, dataCheck(n, JSON.parse(readFileSync(join(FIXTURES_DIR, n, 'expect.json'), 'utf8')))]));

test('fixtures exist for every canary and the clean split', () => {
  for (const n of ['clean', 'duplicate-turns', 'wrong-label', 'leaked-anchor-name', 'same-family-judge', 'missing-lineage', 'family-skew', 'unreviewed', 'model-made-labels']) {
    assert.ok(names.includes(n), `missing fixture ${n}`);
  }
});

for (const name of names) {
  test(`canary ${name}`, async () => {
    const expect = JSON.parse(readFileSync(join(FIXTURES_DIR, name, 'expect.json'), 'utf8'));
    const { status, out } = await results[name];
    assert.equal(status, expect.exit, out);
    if (expect.exit === 1) {
      assert.ok(out.includes(expect.reason), `expected reason "${expect.reason}" in:\n${out}`);
      assert.match(out, /data:check: FAIL/);
    } else {
      assert.match(out, /data:check: pass/);
      assert.ok(!/: fail — /.test(out), out);
    }
  });
}

test('fixtures are exactly what buildCanaries produces from the smoke split (byte-identical rebuild)', () => {
  const out = mkdtempSync(join(tmpdir(), 'canary-rebuild-'));
  assert.deepEqual(buildCanaries(SMOKE_DIR, out).sort(), names);
  for (const n of names) for (const f of readdirSync(join(FIXTURES_DIR, n))) {
    assert.equal(readFileSync(join(out, n, f), 'utf8'), readFileSync(join(FIXTURES_DIR, n, f), 'utf8'), `${n}/${f}`);
  }
});

test('--calibration points the gate at a fixture\'s own calibration file', async () => {
  const empty = join(scratch, 'empty-calibration.json');
  writeFileSync(empty, '[]');
  assert.match((await results.clean).out, /roles: ok — /);
  assert.match((await dataCheck('clean', { calibration: empty })).out, /roles: exploratory — /);
});
