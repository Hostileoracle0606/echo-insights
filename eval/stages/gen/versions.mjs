// Immutable split versions: a version id is the split name plus a hash of its
// worlds.jsonl; before a build overwrites a split, the old files are archived.
import { createHash } from 'node:crypto';
import { copyFileSync, existsSync, mkdirSync, readFileSync } from 'node:fs';
import { basename, join } from 'node:path';

// Alias splits (eval/alias) are versioned by cases.jsonl and also keep their QA output.
const FILES = ['worlds.jsonl', 'cases.jsonl', 'manifest.json', 'writer-cache.json', 'diversity.json', 'card.json', 'qa.jsonl', 'disagreements.json'];

export function versionId(split, worldsText) {
  return `${split}@${createHash('sha256').update(worldsText).digest('hex').slice(0, 12)}`;
}

/** Copies the current files to <splitDir>/versions/<id>/. Returns the id, or null if nothing is built yet. `main` is the file the id hashes. */
export function archiveVersion(splitDir, { main = 'worlds.jsonl' } = {}) {
  const worldsPath = join(splitDir, main);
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

/**
 * The owner's review tally survives a rebuild only when the rebuild produced the very same version
 * (same content hash): a review of other text never carries over. Returns { review } or {}.
 */
export function carriedReview(oldManifest, newVersion) {
  if (!oldManifest?.review || !newVersion || oldManifest.version !== newVersion) return {};
  if (oldManifest.review.version && oldManifest.review.version !== newVersion) return {};
  return { review: oldManifest.review };
}

/** The manifest currently on disk in a split dir, or null. */
export function readManifest(splitDir) {
  const p = join(splitDir, 'manifest.json');
  return existsSync(p) ? JSON.parse(readFileSync(p, 'utf8')) : null;
}

/**
 * <splitDir>/regenerate.json: rows the owner marked wrong, to be written again (never edited by hand).
 * Shape { "<case, query or world id>": round } with round a positive integer; raising the round asks for
 * yet another rewrite. Missing file = {}. The rebuild that applies it produces a new version.
 */
export function loadRegenerate(splitDir) {
  const p = join(splitDir, 'regenerate.json');
  if (!existsSync(p)) return {};
  const raw = JSON.parse(readFileSync(p, 'utf8'));
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) throw new Error(`${p}: must be an object { id: round }`);
  for (const [id, round] of Object.entries(raw)) if (!Number.isInteger(round) || round < 1) throw new Error(`${p}: ${id} needs a positive integer round, not ${JSON.stringify(round)}`);
  return raw;
}

/**
 * Benchmark splits rewrite whole worlds (turns and questions are written together and reviewed together):
 * maps each regenerate.json id (a world id or one of its query ids) to its world, with the highest round.
 * Throws on an id no built world has, so a typo never silently regenerates nothing.
 */
export function regenerateWorlds(regenerate, records) {
  const worldOf = new Map();
  for (const r of records) {
    worldOf.set(r.world.id, r.world.id);
    for (const q of r.world.queries ?? []) worldOf.set(q.id, r.world.id);
  }
  const out = new Map();
  for (const [id, round] of Object.entries(regenerate)) {
    const w = worldOf.get(id);
    if (!w) throw new Error(`regenerate.json: ${id} is not a world or query of this split`);
    out.set(w, Math.max(out.get(w) ?? 0, round));
  }
  return out;
}
