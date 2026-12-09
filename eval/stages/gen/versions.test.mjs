import assert from 'node:assert/strict';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';

import { archiveVersion, versionId } from './versions.mjs';

test('the same text gives the same id, changed text a new one', () => {
  const a = versionId('test', 'abc\n');
  assert.equal(a, versionId('test', 'abc\n'));
  assert.match(a, /^test@[0-9a-f]{12}$/);
  assert.notEqual(a, versionId('test', 'abd\n'));
  assert.notEqual(a, versionId('val', 'abc\n'));
});

function fixture() {
  const dir = mkdtempSync(join(tmpdir(), 'versions-'));
  writeFileSync(join(dir, 'worlds.jsonl'), '{"a":1}\n');
  writeFileSync(join(dir, 'manifest.json'), '{"split":"test"}\n');
  writeFileSync(join(dir, 'writer-cache.json'), '{}\n');
  return dir;
}

test('archiveVersion copies the three files and never overwrites', () => {
  const dir = fixture();
  const id = archiveVersion(dir);
  assert.match(id, /^test@[0-9a-f]{12}$/);
  const target = join(dir, 'versions', id);
  for (const f of ['worlds.jsonl', 'manifest.json', 'writer-cache.json']) assert.ok(existsSync(join(target, f)));
  writeFileSync(join(target, 'worlds.jsonl'), 'tampered\n');
  assert.equal(archiveVersion(dir), id);
  assert.equal(readFileSync(join(target, 'worlds.jsonl'), 'utf8'), 'tampered\n');
});

test('archiveVersion is a no-op when there is nothing built yet', () => {
  const dir = mkdtempSync(join(tmpdir(), 'versions-'));
  mkdirSync(join(dir, 'x'));
  assert.equal(archiveVersion(dir), null);
  assert.ok(!existsSync(join(dir, 'versions')));
});

test('archiveVersion also keeps diversity.json and card.json when present', () => {
  const dir = fixture();
  writeFileSync(join(dir, 'diversity.json'), '{"status":"ok"}\n');
  writeFileSync(join(dir, 'card.json'), '{}\n');
  const target = join(dir, 'versions', archiveVersion(dir));
  assert.ok(existsSync(join(target, 'diversity.json')) && existsSync(join(target, 'card.json')));
});

test('archiveVersion versions an alias split by its cases.jsonl and keeps its QA files', () => {
  const dir = mkdtempSync(join(tmpdir(), 'versions-'));
  writeFileSync(join(dir, 'cases.jsonl'), '{"id":"a1"}\n');
  writeFileSync(join(dir, 'manifest.json'), '{"split":"val"}\n');
  for (const f of ['qa.jsonl', 'disagreements.json', 'writer-cache.json']) writeFileSync(join(dir, f), '{}\n');
  const id = archiveVersion(dir, { main: 'cases.jsonl' });
  assert.equal(id, versionId('val', '{"id":"a1"}\n'));
  for (const f of ['cases.jsonl', 'manifest.json', 'qa.jsonl', 'disagreements.json', 'writer-cache.json']) assert.ok(existsSync(join(dir, 'versions', id, f)), f);
});

import { carriedReview } from './versions.mjs';

test('A2: a rebuild with the same version keeps manifest.review; a new version never inherits it', () => {
  const review = { reviewer: 'owner', perFamily: { a: { ok: 50, wrong: 0, unreviewed: 0, of: 50 } }, wrongIds: [], batches: [1] };
  const old = { version: 'test@aaaaaaaaaaaa', review };
  assert.deepEqual(carriedReview(old, 'test@aaaaaaaaaaaa'), { review });
  assert.deepEqual(carriedReview(old, 'test@bbbbbbbbbbbb'), {});
  assert.deepEqual(carriedReview({ version: 'test@aaaaaaaaaaaa' }, 'test@aaaaaaaaaaaa'), {});
  assert.deepEqual(carriedReview(null, 'test@aaaaaaaaaaaa'), {});
  assert.deepEqual(carriedReview({ version: 'test@aaaaaaaaaaaa', review: { ...review, version: 'test@cccccccccccc' } }, 'test@aaaaaaaaaaaa'), {});
});

test('A2: both builds carry manifest.review through carriedReview with the new version id', () => {
  for (const f of ['../../alias/build.ts', './build.ts']) {
    const src = readFileSync(new URL(f, import.meta.url), 'utf8');
    assert.match(src, /readManifest\(dir\)[\s\S]*archiveVersion\(dir/, `${f} reads the old manifest before archiving`);
    assert.match(src, /\.\.\.carriedReview\(oldManifest, versionId\(split, /, `${f} spreads carriedReview into the manifest`);
  }
});

import { loadRegenerate, regenerateWorlds } from './versions.mjs';

test('A3: regenerate.json maps owner-marked ids to rounds and refuses bad rounds and unknown ids', () => {
  const dir = mkdtempSync(join(tmpdir(), 'regen-'));
  assert.deepEqual(loadRegenerate(dir), {});
  writeFileSync(join(dir, 'regenerate.json'), JSON.stringify({ 'test-20001-q2': 1, 'test-20002': 2 }));
  const regen = loadRegenerate(dir);
  const records = [
    { world: { id: 'test-20001', queries: [{ id: 'test-20001-q1' }, { id: 'test-20001-q2' }] } },
    { world: { id: 'test-20002', queries: [{ id: 'test-20002-q1' }] } },
    { world: { id: 'test-20003', queries: [] } },
  ];
  assert.deepEqual([...regenerateWorlds(regen, records)], [['test-20001', 1], ['test-20002', 2]]);
  assert.throws(() => regenerateWorlds({ 'test-29999-q1': 1 }, records), /not a world or query/);
  writeFileSync(join(dir, 'regenerate.json'), JSON.stringify({ x: 0 }));
  assert.throws(() => loadRegenerate(dir), /positive integer/);
});
