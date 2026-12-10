import assert from 'node:assert/strict';
import test from 'node:test';

import { familyLoss } from './familyloss.mjs';

const q = (id, family) => ({ id, family });

test('dropped worlds and deduped queries both count as loss', () => {
  const kept = [{ world: { queries: [q('a1', 'x'), q('a2', 'x'), q('a3', 'y')] } }];
  const dropped = [{ queries: [q('d1', 'x'), q('d2', 'z')] }];
  const out = familyLoss(kept, dropped, new Set(['a1', 'a3']));
  assert.deepEqual(out, { x: { generated: 3, kept: 1 }, y: { generated: 1, kept: 1 }, z: { generated: 1, kept: 0 } });
});
