import { readFileSync } from 'node:fs';

export const CLASSES = {
  memory: ['correct', 'stale', 'abstain'],
  alias: ['same', 'pick', 'new', 'ambiguous'],
};
export const BALANCE_MIN_ROWS = 30;
export const BALANCE_TOLERANCE = 0.1;

const isStr = (x) => typeof x === 'string' && x.length > 0;
const isObj = (x) => x !== null && typeof x === 'object' && !Array.isArray(x);

export function loadAnchor(path) {
  return readFileSync(path, 'utf8')
    .split('\n')
    .filter((l) => l.trim())
    .map((l, i) => {
      try { return JSON.parse(l); } catch { throw new Error(`${path}:${i + 1}: invalid JSON`); }
    });
}

/** Share of each verdictClass among rows of `kind`. */
export function balance(rows, kind) {
  const of = rows.filter((r) => r?.kind === kind);
  const out = Object.fromEntries((CLASSES[kind] ?? []).map((c) => [c, 0]));
  for (const r of of) if (r.verdictClass in out) out[r.verdictClass] += 1 / of.length;
  return out;
}

function memoryValueErrors(v, at) {
  const e = [];
  if (!isObj(v)) return [`${at}: memory label value must be an object`];
  if (!Array.isArray(v.expect_retrieved) || !v.expect_retrieved.every(isStr)) e.push(`${at}: expect_retrieved must be an array of strings`);
  if (v.expect_not_retrieved !== undefined && (!Array.isArray(v.expect_not_retrieved) || !v.expect_not_retrieved.every(isStr))) e.push(`${at}: expect_not_retrieved must be an array of strings`);
  if (v.stale_text !== undefined && !isStr(v.stale_text)) e.push(`${at}: stale_text must be a string`);
  if (v.expect_status !== undefined && !isStr(v.expect_status)) e.push(`${at}: expect_status must be a string`);
  if (v.expect_ambiguity !== undefined && typeof v.expect_ambiguity !== 'boolean') e.push(`${at}: expect_ambiguity must be a boolean`);
  return e;
}

export function validateAnchor(rows) {
  const errs = [];
  const seen = new Set();
  rows.forEach((r, i) => {
    const at = isStr(r?.id) ? `row ${r.id}` : `row #${i}`;
    if (!isObj(r)) { errs.push(`${at}: not an object`); return; }
    if (!isStr(r.id)) errs.push(`${at}: id missing`);
    else if (seen.has(r.id)) errs.push(`${at}: duplicate id`);
    else seen.add(r.id);
    if (!CLASSES[r.kind]) errs.push(`${at}: kind must be memory or alias`);
    else if (!CLASSES[r.kind].includes(r.verdictClass)) errs.push(`${at}: verdictClass must be one of ${CLASSES[r.kind].join('|')} for ${r.kind}`);
    if (r.author !== 'human') errs.push(`${at}: author must be 'human'`);
    if (!isStr(r.writtenAt) || Number.isNaN(Date.parse(r.writtenAt))) errs.push(`${at}: writtenAt must be an ISO date`);
    if (!Array.isArray(r.history) || r.history.length === 0 || !r.history.every((h) => isObj(h) && Number.isInteger(h.session) && Array.isArray(h.turns) && h.turns.length > 0 && h.turns.every(isStr))) errs.push(`${at}: history must be [{ session, turns: string[] }]`);
    if (!isStr(r.ask)) errs.push(`${at}: ask missing`);

    let entityIds = null;
    if (r.kind === 'alias') {
      if (!Array.isArray(r.entities) || r.entities.length === 0 || !r.entities.every((e) => isObj(e) && isStr(e.id) && isStr(e.name))) errs.push(`${at}: alias rows need entities: [{ id, name }]`);
      else entityIds = new Set(r.entities.map((e) => e.id));
    }

    const checkLabel = (l, where) => {
      const e = [];
      if (!isObj(l)) return [`${where}: must be an object`];
      if (!CLASSES[r.kind]?.includes(l.verdictClass)) e.push(`${where}: verdictClass must be one of ${(CLASSES[r.kind] ?? []).join('|')}`);
      if (l.value === undefined || l.value === null) { e.push(`${where}: value missing`); return e; }
      if (r.kind === 'memory') e.push(...memoryValueErrors(l.value, where));
      else if (r.kind === 'alias') {
        const id = isObj(l.value) ? l.value.entityId : undefined;
        const needs = l.verdictClass === 'same' || l.verdictClass === 'pick';
        if (!isObj(l.value)) e.push(`${where}: alias value must be an object`);
        else if (id != null && !isStr(id)) e.push(`${where}: entityId must be a string`);
        else if (id != null && entityIds && !entityIds.has(id)) e.push(`${where}: entityId '${id}' is not one of the row's entities`);
        else if (id == null && needs) e.push(`${where}: entityId required for ${l.verdictClass}`);
      }
      return e;
    };

    if (!Array.isArray(r.labels) || !r.labels.every((l) => isObj(l) && ['owner', 'second'].includes(l.by))) {
      errs.push(`${at}: labels must be [{ by: 'owner'|'second', verdictClass, value }]`);
      return;
    }
    const bys = r.labels.map((l) => l.by);
    if (!bys.includes('owner')) errs.push(`${at}: needs an owner label`);
    if (new Set(bys).size !== bys.length) errs.push(`${at}: at most one label per labeller`);
    for (const l of r.labels) errs.push(...checkLabel(l, `${at} ${l.by} label`));

    const owner = r.labels.find((l) => l.by === 'owner');
    const second = r.labels.find((l) => l.by === 'second');
    if (!isObj(r.resolved)) errs.push(`${at}: resolved must be a label { verdictClass, value }`);
    else {
      errs.push(...checkLabel(r.resolved, `${at} resolved`));
      const disagree = owner && second && owner.verdictClass !== second.verdictClass;
      if (owner && !disagree && r.resolved.verdictClass !== owner.verdictClass) errs.push(`${at}: resolved.verdictClass must equal the owner's when there is no disagreement`);
    }
  });

  for (const kind of Object.keys(CLASSES)) {
    const n = rows.filter((r) => r?.kind === kind).length;
    if (n < BALANCE_MIN_ROWS) continue;
    const target = 1 / CLASSES[kind].length;
    for (const [c, share] of Object.entries(balance(rows, kind))) {
      if (Math.abs(share - target) > BALANCE_TOLERANCE + 1e-9) errs.push(`${kind} balance: ${c} is ${(share * 100).toFixed(0)}% of ${n} rows, target ${(target * 100).toFixed(0)}% ±10 points`);
    }
  }
  return errs;
}
