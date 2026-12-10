/**
 * Per question family: `generated` counts every query of every world the build
 * attempted (kept worlds plus dropped ones), `kept` counts those surviving world
 * drops and dedup. generated - kept is the total loss.
 * keptWorlds: worlds.jsonl rows; droppedWorlds: world objects; keptIds: Set of query ids.
 */
export function familyLoss(keptWorlds, droppedWorlds, keptIds) {
  const out = {};
  const bump = (family, key) => { (out[family] ??= { generated: 0, kept: 0 })[key] += 1; };
  for (const { world } of keptWorlds) for (const q of world.queries) { bump(q.family, 'generated'); if (keptIds.has(q.id)) bump(q.family, 'kept'); }
  for (const world of droppedWorlds) for (const q of world.queries) bump(q.family, 'generated');
  return out;
}
