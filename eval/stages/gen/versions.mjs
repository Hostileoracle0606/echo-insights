// Immutable split versions: a version id is the split name plus a hash of its
// worlds.jsonl; before a build overwrites a split, the old files are archived.
import { createHash } from 'node:crypto';
import { copyFileSync, existsSync, mkdirSync, readFileSync } from 'node:fs';
import { basename, join } from 'node:path';

const FILES = ['worlds.jsonl', 'manifest.json', 'writer-cache.json', 'diversity.json', 'card.json'];

export function versionId(split, worldsText) {
  return `${split}@${createHash('sha256').update(worldsText).digest('hex').slice(0, 12)}`;
}

/** Copies the current files to <splitDir>/versions/<id>/. Returns the id, or null if nothing is built yet. */
export function archiveVersion(splitDir) {
  const worldsPath = join(splitDir, 'worlds.jsonl');
  if (!existsSync(worldsPath)) return null;
  const manifestPath = join(splitDir, 'manifest.json');
  const split = existsSync(manifestPath) ? JSON.parse(readFileSync(manifestPath, 'utf8')).split ?? basename(splitDir) : basename(splitDir);
  const id = versionId(split, readFileSync(worldsPath, 'utf8'));
  const target = join(splitDir, 'versions', id);
  if (existsSync(target)) return id;
  mkdirSync(target, { recursive: true });
  for (const f of FILES) if (existsSync(join(splitDir, f))) copyFileSync(join(splitDir, f), join(target, f));
  return id;
}
