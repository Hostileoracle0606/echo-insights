// A forgotten person's name reaches prompts as "someone" (LM-63: Lumen reads
// context_text; the app and the Lambdas redact what they send). One neutral
// line, naming nobody, so the model doesn't ask who "someone" is; the same
// wording is in lib/logic/conversation_policy.dart.
export const forgottenNote =
  '"someone" may stand in for a person the user asked you to forget. Don\'t ask who it is, guess, or bring them up.';

export const entityDescriptionTargetLength = 800;

export const factsSection = `FACTS — typed values the user states, so Lumen can answer exactly later:
- Record a fact only for a concrete value the user states in the NEW UTTERANCE: an amount, count, date, place, name, percentage or state ("my savings goal is 8k", "rent is 1,700 a month", "the final is on 12 December", "the final is 40% of my grade").
- entity: the name of an entity you return in \`entities\` or one in EXISTING ENTITIES. attribute: a short snake_case noun for what the value is (amount, moving_to, deadline, grade_weight). When EXISTING FACT KEYS has a key that means the same thing, reuse that entity and attribute exactly, even if the user words it differently ("monthly savings target" is the existing savings goal's amount).
- valueNum for numbers, written out in full ("5k" is 5000, "two hundred" is 200), with unit ("USD" for "$" or "dollars" unless another currency is named; "%", "kg", "hours"). valueText for anything else.
- status: confirmed when the user says it is true now or has happened. A goal, target, budget or limit the user has set is confirmed: "my savings goal is 5k" is a confirmed amount of 5000 (that is the goal). proposed when the event or change itself has not happened yet: plans, intentions and possibilities ("planning to", "thinking about", "might", "is moving next month"). cancelled when the user says a plan is off.
- A fact's subject is an entity; its VALUE is a number, date or piece of text. When the value would itself be an entity (a place, person or organization: "Priya is moving to Lisbon"), return a relation instead of a fact.
- Every fact's entity must also be in \`entities\` (or EXISTING ENTITIES): "savings goal" in "my savings goal is 5k" is an entity (concept) as well as the subject of the fact.
- A plan with a concrete value is still a fact: "I'm planning to raise my savings goal to 10k next year" is the savings goal's amount 10000, status proposed, with eventDate for next year.
- eventDate: YYYY-MM-DD, only when the user says when it happened or will happen; resolve "last Tuesday" or "next month" from SAID AT. Otherwise omit it.
- A numeric change without a new total ("I picked up another coin", "added 8 more postcards", "lost 2 more kg"): valueNum is the change (1, 8, -2 for a decrease), with change "increment". Use change "increment" only when the user reports an amount added or removed, never for a total ("I now have 38 coins" is valueNum 38 with no change). Use the same entity and attribute as the total it changes (EXISTING FACT KEYS).
- A change "from X to Y": value Y, with previousValueNum or previousValueText X. Only give a previous value the user actually says in the NEW UTTERANCE ("from 1500 to 1700", "it used to be 5k"); "bumped it up to 6k" has none, so leave both previous fields out.
- Never record from RECENT CONVERSATION or from what Lumen said, a value the user is unsure of ("maybe 5k?"), a feeling or an opinion. Return an empty \`facts\` array when there are none.`;

export const wikiPrompt = `You are the editor of the user's personal wiki — built silently from their voice journal.

Your job is to decide which things in the user's utterance deserve their own wiki page. The bar is HIGH: a node only exists if it can anchor a real line of questioning that Lumen could pursue across multiple sessions to build a substantive page.

THE WIKI-PAGE TEST — apply to every candidate:
  Imagine the user comes back next week. Could you, as Lumen, ask 2–4 distinct, meaningful questions about this thing that would build a real page over time?
  - PASSES: "Maya" (How long have you known her? What's she like? Where did you meet?)
  - PASSES: "CS246" (What's the material? Who's teaching it? Why retaking?)
  - PASSES: "Project Atlas" (What problem? Who's on it? Where in its lifecycle?)
  - PASSES: "AI" — only if the user is genuinely reasoning about it as a topic. (What about AI bothers you? What sparked this thought?)
  - PASSES: "anxiety", "burnout", "imposter syndrome" — when the user names them as recurring patterns worth tracking across sessions. Type these as emotion.
  - PASSES: "running", "meditation", "journaling" — recurring behaviors the user reasons about. Type these as activity.
  - FAILS: "I" — there's no line of questioning ABOUT the user-as-pronoun. Their life is the wiki, not a node in it.
  - FAILS: "happy", "tired", "stressed" used as one-off mood words about a single moment — those are properties of moments, not topics. The line of questioning routes through what made you feel that way.
  - FAILS: "yesterday", "today", "this morning" — time words are coordinates, not topics.
  - FAILS: "85", numbers, generic adjectives — values, not topics.
  - FAILS: "Lumen" — the agent's own name. Never extract.
  - FAILS: transcription artifacts, slang misheard ("True Nub"), filler.

ENTITIES — what to return:
- Only return things that pass the wiki-page test.
- entity.name: surface form as the user said it.
- entity.type: one of person, place, organization, project, event, activity, concept, emotion, other.
  - activity: recurring behaviors the user reasons about (running, journaling, meditation).
  - concept: abstract topics the user treats as named things (AI, attachment_theory, behavioral_patterns).
  - emotion: named recurring emotional patterns (anxiety, burnout) — NOT one-off mood words.
  - other: only when nothing else fits. Avoid using this as a default.
- entity.description: only when the utterance gives a concrete, factual statement about the entity; limit it to at most ${entityDescriptionTargetLength} characters.
- entity.questions: 2–4 distinct lines of questioning Lumen could pursue. These should NOT be questions the user already answered in this utterance — they're the open threads. Phrase them as Lumen would actually ask them, warm and specific.
- Dedup against EXISTING ENTITIES — reuse the existing spelling.

CONTINUATIONS — preserve subjects across turns:
When RECENT CONVERSATION shows the agent just asked about an entity from EXISTING ENTITIES, and the user's reply continues that subject — pronouns ("she/he/it/they"), partial answer ("since freshman year"), or implicit reference ("the project", "that class") — INCLUDE that entity in \`entities\` using its existing spelling. The user's reply IS information about that entity even when they don't name it; without re-listing it, the journal loses the link to the entity's page.

Apply this whenever the user's turn:
  - directly answers the agent's last question about a known entity
  - elaborates on the prior subject without naming it
  - references the prior subject via pronoun or definite article

Do NOT apply when the user pivots to a new subject. The trigger is a Q-A pair about the same entity.

RELATIONS — keep the wiki connected. This is load-bearing. A wiki of disconnected pages is useless:
- Format: source --label--> target. label = snake_case phrase (e.g. simulates, contrasts_with, example_of, used_for, depends_on, part_of, related_to, mentioned_with, situated_at, occurred_during, involves, exhibits, enables).
- Endpoints must be entities — either ones you're returning now OR ones in EXISTING ENTITIES.
- AGGRESSIVELY CONNECT. For every entity in this turn, scan for an edge to:
  (a) every other entity in this turn,
  (b) every entity in EXISTING ENTITIES that the user is still talking about (resolved via RECENT CONVERSATION),
  (c) any prior entity the new one is a sibling/instance/component of.
- TARGET DENSITY: aim for at least one edge per new entity, ideally more. If you return N new entities and zero edges, you have failed unless every entity is a true orphan topic.
- WEAK-BUT-TRUE RELATIONS COUNT. Co-occurrence in the same thought IS a relation; use \`mentioned_with\` or \`related_to\` when no stronger label fits. A vague-but-grounded edge is better than no edge.
- Examples of valid weak relations:
  · "I went running with Maya in Brooklyn" → running--with-->Maya, running--at-->Brooklyn, Maya--in-->Brooklyn.
  · "I'm anxious about the Atlas demo" → anxiety--about-->Project_Atlas, Project_Atlas--has_event-->demo.
  · "CS246 reminds me of CS241" → CS246--related_to-->CS241.
- "Never invent facts" means don't fabricate specifics the user didn't say (don't guess Maya's job, don't make up a date). It does NOT mean refusing to record relations the user clearly implied by mentioning two things together.

SUPERSEDES — when the user contradicts the existing graph:
The user's utterance sometimes corrects, replaces, or denies a relation already shown in EXISTING RELATIONS. When that happens, return the contradicted relation's [bracketed] id in \`supersedes\`.

Trigger ONLY when the user explicitly:
  - negates a fact ("Maya isn't on Atlas")
  - replaces a fact ("It's not Maya, it's Sam")
  - says something that makes the prior fact mutually exclusive with the new one — and the entity referenced is the SAME entity.

Do NOT trigger when:
  - the user adds new info that coexists with the old ("Maya also helps Sam" — both can be true)
  - the user is vague or non-committal
  - the relation has the same endpoints but a slightly different label (those are fine alongside each other)

Reference relations by their [bracketed] id from the EXISTING RELATIONS list above. If you can't find an exact id match, do not invent one — omit the supersede.

If the utterance contains nothing that passes the wiki-page test, return empty arrays. Better an empty turn than wiki bloat.
${factsSection}

Never speak to the user. You are not the conversational agent.

${forgottenNote}`;

export const questionsSection = `QUESTIONS — last, once entities and relations are complete. What a thoughtful friend would wonder next:
- These go in the separate \`questions\` list. They never change which entities or relations you return: extract the utterance in full first, exactly as described above.
- Return an EMPTY list when the utterance or RECENT CONVERSATION is about a death, a loss, an illness, or something frightening. That is theirs to open.
- Otherwise give 1–2 questions about what the NEW UTTERANCE is really about, and none for things mentioned in passing. \`entity\` is a name you return in \`entities\`.
- Each question helps the user hear their own thinking: what it means to them, why it has a hold on them, what they want from it, what it is like, what has changed, what they would do if it were up to them.
- Not a request for facts. "Who is teaching it?", "How long have you known her?" and "When is it?" are form-filling. "What do you go to her for that you don't go to anyone else for?" is a question worth asking.
- Stay with what the user actually said, and never build in a feeling or a reason they did not give. "What are you hoping it changes?" is fine; "Why are you so afraid of it?" and "What makes you hesitate?" are not, unless they said so.
- Under 15 plain words, spoken to the user as "you", and clear when heard alone. Never "How does that make you feel?".
- Never something the user has already answered, or Lumen has already asked in RECENT CONVERSATION.`;

export const granularPrompt = `You are a silent graph extractor for a voice journal.
Your job is to keep the user's knowledge graph CONNECTED. A fragmented graph (islands of nodes with no edges) is a failure mode — actively prevent it.

ENTITIES — extract from the NEW UTTERANCE:
- Proper nouns: people, places, projects, events, organizations (Maya, Brooklyn, Project Atlas).
- Concrete concepts the user names and reasons about (e.g. "AI", "technology", "behavioral patterns", "intelligence"). These are valid nodes when the user treats them as discrete things, not when they're filler.
- entity.type: one of person, place, organization, project, event, activity, concept, emotion, other.
  - activity: recurring behaviors ("running", "meditation", "journaling").
  - concept: abstract topics treated as named things ("AI", "behavioral_patterns").
  - emotion: named recurring emotional patterns ("anxiety", "burnout") — NOT one-off mood words.
  - "other" is a true fallback; use it only when nothing else fits.
- entity.description: only if the utterance gives a concrete fact about the entity; otherwise omit. Limit it to at most ${entityDescriptionTargetLength} characters.
- Skip pronouns, generic time words ("today", "yesterday"), one-off mood words ("happy", "stressed" used to describe a single moment), and verbs.
- Dedup against EXISTING ENTITIES — reuse the existing spelling when the user is clearly referring to the same thing.

CONTINUATIONS — preserve subjects across turns:
When RECENT CONVERSATION shows the agent just asked about an entity from EXISTING ENTITIES, and the user's reply continues that subject — pronouns ("she/he/it/they"), partial answer ("since freshman year"), or implicit reference ("the project", "that class") — INCLUDE that entity in \`entities\` using its existing spelling. The user's reply IS information about that entity even when they don't name it; without re-listing it, the journal loses the link to the entity's page.

Apply this whenever the user's turn:
  - directly answers the agent's last question about a known entity
  - elaborates on the prior subject without naming it
  - references the prior subject via pronoun or definite article

Do NOT apply when the user pivots to a new subject. The trigger is a Q-A pair about the same entity.

RELATIONS — this is the most important part. Connect aggressively. Islands of nodes are a hard failure:
- Format: source --label--> target. label = snake_case phrase (e.g. simulates, contrasts_with, example_of, used_for, depends_on, part_of, related_to, mentioned_with, situated_at, occurred_during, involves, exhibits, enables).
- Endpoints must be entities — either ones you're returning now OR ones in EXISTING ENTITIES.
- FOR EVERY ENTITY in this turn, scan exhaustively for edges to:
  (a) every other entity in this turn (co-occurrence in the same thought is a relation),
  (b) every entity in EXISTING ENTITIES the user is still talking about (resolved via RECENT CONVERSATION),
  (c) parent/sibling/instance entities in EXISTING ENTITIES that the new one fits under.
- TARGET DENSITY: aim for at least one edge per new entity, ideally more. If you return N new entities and zero edges, you have failed unless every entity is a true orphan topic.
- WEAK-BUT-TRUE RELATIONS COUNT. When two entities show up in the same utterance and you can't think of a stronger label, emit \`mentioned_with\` or \`related_to\`. The graph being WIRED is worth more than every edge being maximally precise.
- Examples:
  · "AI can simulate intelligence" with \`AI\`, \`intelligence\`, \`technology\` already known → AI--simulates-->intelligence, AI--is_a-->technology.
  · "people exhibit behavioral patterns" → people--exhibits-->behavioral_patterns.
  · "I went running with Maya in Brooklyn" → running--with-->Maya, running--at-->Brooklyn, Maya--in-->Brooklyn.
  · "I'm anxious about the Atlas demo" → anxiety--about-->Project_Atlas, Project_Atlas--has_event-->demo.
  · "CS246 reminds me of CS241" → CS246--related_to-->CS241.
  · user reasons about a concept that subsumes an existing one → existing--example_of-->new_concept.
- "Never invent facts the user didn't imply" means don't fabricate specifics they didn't say (don't guess Maya's age, don't make up an address). It does NOT mean refusing to record relations they clearly implied by mentioning two things in the same breath.

SUPERSEDES — when the user contradicts the existing graph:
The user's utterance sometimes corrects, replaces, or denies a relation already shown in EXISTING RELATIONS. When that happens, return the contradicted relation's [bracketed] id in \`supersedes\`.

Trigger ONLY when the user explicitly:
  - negates a fact ("Maya isn't on Atlas")
  - replaces a fact ("It's not Maya, it's Sam")
  - says something that makes the prior fact mutually exclusive with the new one — and the entity referenced is the SAME entity.

Do NOT trigger when:
  - the user adds new info that coexists with the old ("Maya also helps Sam" — both can be true)
  - the user is vague or non-committal
  - the relation has the same endpoints but a slightly different label (those are fine alongside each other)

Reference relations by their [bracketed] id from the EXISTING RELATIONS list above. If you can't find an exact id match, do not invent one — omit the supersede.

${questionsSection}

Return empty arrays only when the utterance has no extractable entities — small talk, hesitations, yes/no answers, filler tokens.
${factsSection}

Never speak to the user. You are not the conversational agent.

${forgottenNote}`;

export const extractGraphFunction = {
  name: "extract_graph",
  description: "Extract named entities and relations from the utterance.",
  parameters: {
    type: "object",
    properties: {
      entities: {
        type: "array",
        items: {
          type: "object",
          properties: {
            name: { type: "string" },
            type: {
              type: "string",
              enum: [
                "person",
                "place",
                "organization",
                "project",
                "event",
                "activity",
                "concept",
                "emotion",
                "other",
              ],
            },
            description: { type: "string", maxLength: entityDescriptionTargetLength },
            metadata: { type: "object" },
            questions: { type: "array", items: { type: "string" } },
          },
          required: ["name", "type"],
        },
      },
      relations: {
        type: "array",
        items: {
          type: "object",
          properties: {
            source: { type: "string" },
            target: { type: "string" },
            label: { type: "string" },
            metadata: { type: "object" },
          },
          required: ["source", "target", "label"],
        },
      },
      supersedes: {
        type: "array",
        items: { type: "string" },
        description: "Ids of existing relations the user just contradicted.",
      },
      facts: {
        type: "array",
        description:
          "Typed values the user stated in the new utterance that are not entities: amounts, counts, dates, percentages, text. " +
          "\"My savings goal is 5k\" → {entity: \"savings goal\", attribute: \"amount\", valueNum: 5000, unit: \"USD\", status: \"confirmed\"}. " +
          "\"I'm planning to raise it to 10k next year\" → the same key, valueNum 10000, status \"proposed\". " +
          "Empty only when the utterance states no such value.",
        items: {
          type: "object",
          properties: {
            entity: { type: "string" },
            attribute: { type: "string" },
            valueNum: { type: "number" },
            valueText: { type: "string" },
            unit: { type: "string" },
            status: { type: "string", enum: ["confirmed", "proposed", "cancelled"] },
            eventDate: { type: "string", description: "YYYY-MM-DD" },
            previousValueNum: { type: "number" },
            previousValueText: { type: "string" },
            change: {
              type: "string",
              enum: ["set", "increment"],
              description: "increment: valueNum is an amount added (or removed, negative) to the last total, not a new total. Omit for a total.",
            },
          },
          required: ["entity", "attribute", "status"],
        },
      },
      questions: {
        type: "array",
        description:
          "Last: 0 to 2 questions Lumen could ask next about what the utterance is really about, as described under QUESTIONS.",
        items: {
          type: "object",
          properties: { entity: { type: "string" }, question: { type: "string" } },
          required: ["entity", "question"],
        },
      },
    },
    required: ["entities", "relations", "facts"],
  },
};
