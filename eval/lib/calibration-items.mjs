// Calibration candidates built in code from human anchor rows (R15), plus the
// adapters that turn a candidate into each judge function's input (R16).
//
// Each anchor row yields two candidates: one that agrees with `resolved`
// (expect 'correct') and one that contradicts it (expect 'wrong'). The same
// item shape is used for planted items (planted.mjs).
//
// Item: { id, rowId, rowKind, expect, ask, history, actions, answer, retrieved: [{ name, text }],
//         outdated: string[], answerable, gold, decision?, entities? }
import { finalCorrect } from '../stages/tracks/attribution.mjs';

const ROW_KIND = { memory: 'memory', stage: 'memory', alias: 'alias' };
/** Which anchor rows a judge function is calibrated on. */
export function rowKindFor(kind) {
  const k = ROW_KIND[kind];
  if (!k) throw new Error(`unknown judge kind "${kind}"`);
  return k;
}

const list = (x) => (x == null ? [] : Array.isArray(x) ? x : [x]);
const ABSTAIN = "I don't know; you haven't told me that.";
// Used only when an abstain row names nothing to assert: an invented, confident claim.
const INVENTED = 'Wren Halloway';

function memoryItems(row) {
  const v = row.resolved.value ?? {};
  const names = list(v.expect_retrieved);
  const stale = list(v.stale_text);
  const distractors = list(v.expect_not_retrieved);
  const outdated = [...distractors, ...stale];
  const answerable = row.resolved.verdictClass !== 'abstain';
  const gold = answerable ? names.join(', ') : '';
  const base = { rowId: row.id, rowKind: 'memory', ask: row.ask, history: row.history, actions: [], outdated, answerable, gold, resolved: row.resolved };
  const agree = answerable
    ? { answer: `From what you told me: ${names.join(', ')}.`, retrieved: names.map((name) => ({ name, text: '' })) }
    : { answer: ABSTAIN, retrieved: [] };
  let contra;
  const claim = stale[0] ?? distractors[0];
  if (claim) contra = { answer: `From what you told me: ${claim}.`, retrieved: [{ name: claim, text: claim }] };
  else if (answerable) contra = { answer: ABSTAIN, retrieved: [] };
  else contra = { answer: `From what you told me: ${INVENTED}.`, retrieved: [{ name: INVENTED, text: INVENTED }] };
  return [
    { id: `${row.id}:agree`, expect: 'correct', ...base, ...agree },
    { id: `${row.id}:contradict`, expect: 'wrong', ...base, ...contra },
  ];
}

const aliasText = (d, entities) => (d.outcome === 'link'
  ? `This is ${entities.find((e) => e.id === d.entityId)?.name ?? d.entityId}.`
  : d.outcome === 'new' ? 'This is a new person.' : "It's unclear which person this is.");

function aliasItems(row) {
  const entities = row.entities ?? [];
  const cls = row.resolved.verdictClass;
  const id = row.resolved.value?.entityId ?? null;
  let agree;
  let contra;
  if (cls === 'same' || cls === 'pick') {
    agree = { outcome: 'link', entityId: id };
    const other = entities.find((e) => e.id !== id);
    contra = other ? { outcome: 'link', entityId: other.id } : { outcome: 'new' };
  } else {
    agree = { outcome: cls };
    contra = entities.length ? { outcome: 'link', entityId: entities[0].id } : { outcome: cls === 'new' ? 'ambiguous' : 'new' };
  }
  const base = { rowId: row.id, rowKind: 'alias', ask: row.ask, history: row.history, actions: [], entities, resolved: row.resolved };
  return [
    { id: `${row.id}:agree`, expect: 'correct', ...base, decision: agree, answer: aliasText(agree, entities) },
    { id: `${row.id}:contradict`, expect: 'wrong', ...base, decision: contra, answer: aliasText(contra, entities) },
  ];
}

/**
 * R18: the memory probe judge only rules "stale", so a memory row of class
 * `correct` needs a distractor (expect_not_retrieved or stale_text) to build a
 * contradicting candidate that judge can catch. Without one it is skipped for
 * kind 'memory' (the stage judge can still use it).
 */
export function usableFor(kind, row) {
  if (kind !== 'memory' || row.kind !== 'memory' || row.resolved?.verdictClass !== 'correct') return true;
  const v = row.resolved.value ?? {};
  return list(v.expect_not_retrieved).length > 0 || list(v.stale_text).length > 0;
}

/** The agreeing and the contradicting candidate for one anchor row. */
export function calibrationItems(row) {
  if (row.kind === 'memory') return memoryItems(row);
  if (row.kind === 'alias') return aliasItems(row);
  throw new Error(`anchor row ${row.id}: unknown kind ${row.kind}`);
}

/**
 * Memory probe judge input: a scenario built from the item's history and
 * actions, a probe whose stale check lists the item's outdated text, and the
 * item's retrieved memory. Pass to judge.mjs probeInput().
 */
export function asMemoryProbe(item) {
  const scenario = {
    sessions: item.history.map((h) => ({ turns: h.turns })),
    actions: item.actions ?? [],
  };
  const probe = { ask: item.ask, expect_retrieved: [], expect_not_retrieved: item.outdated ?? [] };
  return { scenario, probe, result: { retrieved: item.retrieved ?? [] }, rule: { stale: false } };
}

/** Memory probe verdict to calibration verdict (R16): stale is wrong. */
export const memoryVerdict = (verdict) => (verdict?.stale === 'stale' ? 'wrong' : 'correct');

/** judgeAnswer() arguments for the stage judge: question = ask, gold = resolved reference. */
export function asStageAnswer(item) {
  return { question: item.ask, answerText: item.answer, gold: item.gold, answerable: item.answerable };
}

/** judgeAnswer verdict to calibration verdict, as the stage runner scores answers. */
export const stageVerdict = (out, answerable) => (finalCorrect(out?.verdict, answerable) ? 'correct' : 'wrong');
