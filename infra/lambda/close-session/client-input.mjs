// Request bodies that carry the conversation from the app (LM-56, LM-93).
//
// The app sends the text the model reads: the transcript and, for the card,
// the entities it may remember, and for the brief the memory lists, with every
// name it knows swapped on the device for a stand-in, and every forgotten name
// already redacted on the device. The Lambda uses only that text. It does not
// read conversation_turns, the graph or the stored card or brief, and it does
// not write the database: it hands the result back as plain text, and the app
// seals it with the device key and saves the ciphertext (LM-93,
// contracts/close-session-v3.md).
//
// Everything here is untrusted input from a signed-in caller. Shapes and
// sizes are checked before anything else runs. The caps are about 1.25 times
// what the database itself accepted for plaintext (conversation_turns.text,
// LM-46's RPC caps): the text arrives with names swapped, and a stand-in can
// be longer than the name it replaced, which must not turn into a permanent
// 400. The app clamps to these same numbers (lib/services/model_inputs.dart).

import { createHash } from "node:crypto";

export const inputLimits = Object.freeze({
  turns: 1000,
  // conversation_turns.text is 1..20000 characters.
  turnText: 25_000,
  // All turn text together. The model reads the last 24 000 characters
  // (validate.mjs limits.transcriptChars); the app sends a little more.
  totalTurnChars: 125_000,
  spokenAt: 40,
  // The remember candidates the card may offer (the app sends up to 20).
  candidates: 20,
  entityName: 250,
  // The brief's lists, as the v1 path reads them from the database.
  followUps: 10,
  followUpText: 1250,
  questionEntities: 10,
  questionsPerEntity: 20,
  questionText: 625,
  topEntities: 15,
  standIns: 500,
  // save_session_brief's caps (LM-46), plus headroom.
  focusItems: 10,
  focusText: 625,
  openingThread: 1250,
  // The real line the app swapped back. The runtime clamps what it speaks
  // to save_session_brief's 160 and hands that back for the save.
  openingLine: 200,
});

const entityTypes = new Set([
  "person",
  "place",
  "organization",
  "project",
  "event",
  "activity",
  "concept",
  "emotion",
  "other",
]);

/**
 * How the app names an entity in a v2 body: never by its id, which is the
 * real name's slug, but by a namespaced hash, sha256("<notebookId>:<id>") in
 * hex. The runtime computes the same for the notebook's entities to match
 * them up. Not secret: someone who suspects a name can hash a guess.
 */
export function entityKey(notebookId, entityId) {
  return createHash("sha256").update(`${notebookId}:${entityId}`).digest("hex");
}

const entityKeyPattern = /^[0-9a-f]{64}$/;

const isObject = (value) => value !== null && typeof value === "object" && !Array.isArray(value);

const boundedString = (value, max, { allowEmpty = false } = {}) =>
  typeof value === "string" && value.length <= max && (allowEmpty || value.trim().length > 0);

const revision = (value) => Number.isSafeInteger(value) && value >= 0;

/**
 * The parsed JSON body: an object, or {} when there is none or it isn't
 * JSON (v1 treated an unreadable body as a plain final close; that stays).
 */
export function readBody(event) {
  let body = event?.body;
  if (typeof body !== "string" || body.length === 0) return {};
  try {
    if (event.isBase64Encoded) body = Buffer.from(body, "base64").toString("utf8");
    const parsed = JSON.parse(body);
    return isObject(parsed) ? parsed : {};
  } catch {
    return {};
  }
}

/** Turns in conversation order, as { speaker, text, spoken_at? }, or null. */
function parseTurns(value) {
  if (!Array.isArray(value) || value.length === 0 || value.length > inputLimits.turns) return null;
  let total = 0;
  const turns = [];
  for (const turn of value) {
    if (!isObject(turn)) return null;
    if (turn.speaker !== "user" && turn.speaker !== "assistant") return null;
    if (!boundedString(turn.text, inputLimits.turnText)) return null;
    total += turn.text.length;
    if (total > inputLimits.totalTurnChars) return null;
    const parsed = { speaker: turn.speaker, text: turn.text };
    if (turn.spokenAt != null) {
      if (
        !boundedString(turn.spokenAt, inputLimits.spokenAt) ||
        Number.isNaN(Date.parse(turn.spokenAt))
      ) {
        return null;
      }
      parsed.spoken_at = turn.spokenAt;
    }
    turns.push(parsed);
  }
  return turns;
}

function parseStrings(value, maxItems, maxLength) {
  if (!Array.isArray(value) || value.length > maxItems) return null;
  return value.every((item) => boundedString(item, maxLength)) ? [...value] : null;
}

/**
 * POST /close, v3: { version: 3, draft?, turns, candidates, sourceRevision }.
 * `candidates` is [{ key, name, type, isNew }]: the entities the card may
 * remember, in the order the app chose, named by [entityKey] and the
 * stand-in name. Returns the parsed request, or null when the body is
 * malformed, too large, or not version 3 (the older shapes are gone: they
 * read the database and saved plaintext).
 */
export function parseCloseRequest(body) {
  if (body.version !== 3) return null;
  if (body.draft != null && typeof body.draft !== "boolean") return null;
  const turns = parseTurns(body.turns);
  if (!turns) return null;
  const rawCandidates = body.candidates ?? [];
  if (!Array.isArray(rawCandidates) || rawCandidates.length > inputLimits.candidates) return null;
  const candidates = [];
  const seen = new Set();
  for (const candidate of rawCandidates) {
    if (!isObject(candidate)) return null;
    if (typeof candidate.key !== "string" || !entityKeyPattern.test(candidate.key)) return null;
    if (seen.has(candidate.key)) return null;
    seen.add(candidate.key);
    if (!boundedString(candidate.name, inputLimits.entityName)) return null;
    if (candidate.isNew != null && typeof candidate.isNew !== "boolean") return null;
    candidates.push({
      key: candidate.key,
      name: candidate.name.trim(),
      type: entityTypes.has(candidate.type) ? candidate.type : "other",
      isNew: candidate.isNew === true,
    });
  }
  if (!revision(body.sourceRevision)) return null;
  return {
    version: 3,
    draft: body.draft === true,
    turns,
    candidates,
    sourceRevision: body.sourceRevision,
  };
}

/**
 * POST /brief, v3. Two shapes:
 * - write: { version: 3, turns, previous, followUps, questions, topEntities,
 *   standIns, sourceRevision } returns the brief text, unsaved;
 * - speak: { version: 3, speak: { openingLine, speakToken } } returns the
 *   audio for the line the app has swapped the names back into. The token
 *   comes from the write (see speak-token.mjs).
 * Returns the parsed request, or null (including for any other version: the
 * older shapes read the database and saved plaintext).
 */
export function parseBriefRequest(body) {
  if (body.version !== 3) return null;

  if (body.speak != null) {
    const speak = body.speak;
    if (!isObject(speak)) return null;
    if (!boundedString(speak.openingLine, inputLimits.openingLine)) return null;
    if (!boundedString(speak.speakToken, 2000)) return null;
    return {
      version: 3,
      kind: "speak",
      openingLine: speak.openingLine.trim(),
      speakToken: speak.speakToken,
    };
  }

  const turns = parseTurns(body.turns);
  if (!turns) return null;

  let previous = null;
  if (body.previous != null) {
    if (!isObject(body.previous)) return null;
    const focus = parseStrings(body.previous.focus ?? [], inputLimits.focusItems, inputLimits.focusText);
    const thread = body.previous.openingThread ?? "";
    if (!focus || !boundedString(thread, inputLimits.openingThread, { allowEmpty: true })) {
      return null;
    }
    previous = { focus, openingThread: thread };
  }

  const followUps = parseStrings(body.followUps ?? [], inputLimits.followUps, inputLimits.followUpText);
  if (!followUps) return null;

  const rawQuestions = body.questions ?? [];
  if (!Array.isArray(rawQuestions) || rawQuestions.length > inputLimits.questionEntities) {
    return null;
  }
  const questions = [];
  for (const item of rawQuestions) {
    if (!isObject(item) || !boundedString(item.name, inputLimits.entityName)) return null;
    const list = parseStrings(item.questions, inputLimits.questionsPerEntity, inputLimits.questionText);
    if (!list || list.length === 0) return null;
    questions.push({ name: item.name, questions: list });
  }

  const rawTop = body.topEntities ?? [];
  if (!Array.isArray(rawTop) || rawTop.length > inputLimits.topEntities) return null;
  const topEntities = [];
  for (const item of rawTop) {
    if (!isObject(item) || !boundedString(item.name, inputLimits.entityName)) return null;
    if (!entityTypes.has(item.type)) return null;
    topEntities.push({ name: item.name, type: item.type });
  }

  // The stand-ins the app swapped into this request, so the speak step can
  // tell which words of the written line are names.
  const standIns = parseStrings(body.standIns ?? [], inputLimits.standIns, inputLimits.entityName);
  if (!standIns) return null;

  if (!revision(body.sourceRevision)) return null;
  return {
    version: 3,
    kind: "write",
    standIns,
    turns,
    previous,
    followUps,
    questions,
    topEntities,
    sourceRevision: body.sourceRevision,
  };
}

/**
 * The revision a card or brief written from the app's transcript is for: the
 * notebook's, unless the app read the transcript at an earlier one. A turn
 * saved after the app read the transcript must not count as covered.
 */
export function effectiveRevision(databaseRevision, clientRevision) {
  return Math.min(Number(databaseRevision), clientRevision);
}
