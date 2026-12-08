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
