// Prompts and output schemas for the Claude writer. Claude writes language
// only: what each turn must say and what each question must ask come from
// world.mjs.

export const TURNS_SYSTEM = `You write what a person says out loud to Lumen, a voice journal companion, in one conversation. You are given the facts this conversation must state, each with an id.

Rules:
- Write 1 or 2 turns in natural, casual first-person speech (the person is "I"; Lumen is not addressed by name). No stage directions, no quotes around speech.
- Every fact must be stated in exactly one turn; list the ids of the facts each turn states in factIds.
- Use each person's full name the first time they come up in this conversation; a first name is fine after that. Use place, organisation, project and event names exactly as given.
- Say nothing that isn't in the facts: no new people, places, dates or details, and nothing that the facts don't establish yet.
- Corrections should sound like real self-corrections ("actually, ...").`;

export const QUERIES_SYSTEM = `You write the questions a person later asks Lumen, their voice journal companion, about things they told it before. Each question comes with an intent saying what to ask and a list of words it must not use.

Rules:
- One question per id, spoken naturally in the first person, as one sentence or two short ones.
- Follow the style instruction for every question.
- Never use any of the avoid words, and never state or hint at the answer.
- Ask only what the intent asks; don't add details or names it doesn't give.
- Don't reach for stock wording. Questions from many conversations are compared with each other, and any stretch of eight identical words counts as a leak. So avoid set phrases such as "that thing I've been working on with my ...", "how's it coming along", "what did I say ... does for a living" and "I mentioned it to you at some point". Refer to a shared project or activity in your own words (a side project, a plan, the effort, the build, what we're doing together), and build each question around its own shape: the question's "shape" line says how to open or frame it.`;

export const TURNS_SCHEMA = {
  type: 'object',
  properties: {
    turns: {
      type: 'array',
      minItems: 1,
      maxItems: 2,
      items: {
        type: 'object',
        properties: { text: { type: 'string' }, factIds: { type: 'array', items: { type: 'string' } } },
        required: ['text', 'factIds'],
        additionalProperties: false,
      },
    },
  },
  required: ['turns'],
  additionalProperties: false,
};

export const QUERIES_SCHEMA = {
  type: 'object',
  properties: {
    queries: {
      type: 'array',
      items: {
        type: 'object',
        properties: { id: { type: 'string' }, text: { type: 'string' } },
        required: ['id', 'text'],
        additionalProperties: false,
      },
    },
  },
  required: ['queries'],
  additionalProperties: false,
};

export function turnsPrompt(session, facts, retryErrors = [], attempt = 0) {
  const lines = facts.map((f) => `[${f.id}] ${f.statement}`).join('\n');
  const retry = retryErrors.length ? `\n\nAttempt ${attempt + 1}. A previous attempt was rejected for these reasons; fix them:\n- ${retryErrors.join('\n- ')}` : '';
  return `<session>${session}</session>\n<facts>\n${lines}\n</facts>${retry}`;
}

// Sentence shapes handed out per question id, so questions with the same intent
// (the paraphrase template asks the same thing in every world) don't converge on
// one wording. Disjoint per split, like PHRASING_SETS in write.mjs (a framing used
// in one split never appears in another), and each set fits its split's style.
// Chosen from a hash of the id: reproducible, no randomness.
export const SHAPES = {
  train: [
    'open with a short aside about what you were just doing',
    'lead with a time reference (this morning, lately, the other day)',
    'put the person or role first, then ask',
    'start with a connective such as "Also" or "Oh, and"',
    'begin with the topic, then the question word',
    'frame it as wanting an update',
  ],
  val: [
    'use a bare noun phrase and a question mark',
    'start with "Quick one"',
    'trail off right after naming the person or role',
    'put the question word last',
    'drop the subject, as in a text message',
  ],
  test: [
    'open with a clause about a related moment, then the ask',
    'start with "I was wondering"',
    'use "Remind me" as a gentle prompt',
    'close with a friendly tag such as "if you remember"',
    'say what you half-remember and let Lumen complete it',
    'use precise, record-like wording ("on file", "as recorded")',
  ],
  // Anchor set only (eval/anchor).
  anchor: [
    'name the place or occasion first, then the question',
    'start with "Hang on"',
    'end with a short guess of your own',
    'tuck the question into the middle of the sentence',
  ],
};

const shapeFor = (split, id) => {
  const set = SHAPES[split];
  return set ? set[[...String(id)].reduce((h, c) => (h * 31 + c.charCodeAt(0)) >>> 0, 7) % set.length] : null;
};

export function queriesPrompt(queries, style, retryErrors = [], attempt = 0, split = null) {
  const lines = queries.map((q) => `[${q.id}] intent: ${q.intent}${q.avoidTerms.length ? ` | avoid: ${q.avoidTerms.join(', ')}` : ''}${shapeFor(split, q.id) ? `\n  shape: ${shapeFor(split, q.id)}` : ''}`).join('\n');
  const retry = retryErrors.length ? `\n\nAttempt ${attempt + 1}. A previous attempt was rejected for these reasons; fix them:\n- ${retryErrors.join('\n- ')}` : '';
  return `<style>${style}</style>\n<questions>\n${lines}\n</questions>${retry}`;
}
