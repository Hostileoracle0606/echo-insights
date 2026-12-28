import { forgottenNote } from "./prompts.mjs";
import { cleanText } from "./validate.mjs";

export const briefLimits = Object.freeze({
  focusItems: 4,
  focus: 140,
  openingThread: 200,
  openingLine: 160,
});

export const briefPrompt = `You prepare how Lumen, a voice companion, will open its next conversation with this person. You write a short brief for Lumen and the exact words Lumen will say first. The words are spoken aloud in Lumen's voice, the moment the person starts a new conversation.

THE OPENING LINE (openingLine, at most ${briefLimits.openingLine} characters)
- It will be heard at the start of the next conversation, which could be hours or weeks later. By then their life has moved on and you know nothing about it. So the opening makes room for whatever they are bringing now. It does not carry on the conversation that just ended.
- Almost always, that is a short, warm hello and one open question about them, with no topic in it: "Hey, good to see you. What's been going on?" or "Hey, you. How have you been?" Then leave openingThread empty ("").
- The one exception is unfinished news: something specific they were waiting on, that will have an outcome a friend would want to hear, such as an interview, a result, an exam, a trip or a hard talk they were about to have. Then ask about that one thread, lightly: "Hey, good to see you. Any news on the interview?"
- These are NOT unfinished news, however much they talked about them: a project, an app, their job, a hobby, a plan that is simply ongoing, an idea they were exploring, a feeling, a question of Lumen's they didn't answer. If you are unsure, it is not unfinished news.
- Never use a detail, a phrase or an image from the conversation that just ended.
- Say it differently from the greeting that conversation began with. One or two short sentences, easy to say aloud. One topic at most. Never introduce Lumen ("I'm Lumen"). Never sound like a database: no "I remember", "you told me", "according to my notes", "last time you said".
- Never ask the previous brief's opening thread again unless the person brought it up again themselves. Answering Lumen's question about it is not bringing it up. If they declined it or changed the subject ("let's talk about something else", "can we move on from that", a short answer and then a new topic), it is set aside: keep it out of the opening line and out of focus until they raise it again.
- You can't know whether something they were waiting on has happened by then, so word the question so it works either way: "Any news on the interview?", not "How did the interview go?" or "Are you ready for Thursday?". No calendar dates or day names, and no "today", "tonight", "tomorrow" or "yesterday". CONVERSATION DATE below tells you when this conversation happened.
- A painful topic (loss, illness, conflict, anything they were clearly upset about) never opens the conversation, unless the person framed it as something to follow up on ("I'll tell you how the scan goes"). Then ask gently and openly. Otherwise use a warm greeting with no specific question: "Hey, good to see you. How are you doing?"

WHAT TO WRITE (call write_session_brief exactly once)
- focus: 1 to ${briefLimits.focusItems} short lines, each at most ${briefLimits.focus} characters, on what matters most to this person right now across everything below, not only the last conversation. Plain facts, not quotes. Write about them as "they"; never guess whether they are a man or a woman. Carry open plans and unresolved things forward from the previous brief until the conversation shows they are settled.
- openingThread: at most ${briefLimits.openingThread} characters. Only when the opening line asks about unfinished news: what it is, so Lumen understands the answer. Otherwise leave openingThread empty (""), which is the usual case. Never invent a thread to fill it.
- openingLine: as above.

Never invent. Every fact comes from what the person said, the previous brief, or the memory lists. Lumen's own lines are context only; never turn Lumen's suggestions into the person's plans. If little was said, write less.

${forgottenNote}`;

export function writeSessionBriefFunction() {
  return {
    name: "write_session_brief",
    description: "Write the brief and the opening line for the next conversation.",
    parameters: {
      type: "object",
      properties: {
        focus: {
          type: "array",
          minItems: 1,
          maxItems: briefLimits.focusItems,
          items: { type: "string", maxLength: briefLimits.focus },
        },
        openingThread: {
          type: "string",
          maxLength: briefLimits.openingThread,
          description:
            'The unfinished news the opening line asks about. Empty ("") when the line asks nothing specific.',
        },
        openingLine: { type: "string", maxLength: briefLimits.openingLine },
      },
      required: ["focus", "openingThread", "openingLine"],
    },
  };
}

/**
 * The model's arguments, cleaned and bounded, or null when anything the
 * opener needs is missing (no focus line, or no opening line). Nothing is
 * saved for a null. An empty openingThread is valid: the "no safe thread"
 * case, where the line is a warm greeting with no specific question.
 */
export function briefFromModel(args) {
  if (!args || typeof args !== "object") return null;
  const focus = (Array.isArray(args.focus) ? args.focus : [])
    .map((item) => cleanText(item, briefLimits.focus))
    .filter(Boolean)
    .slice(0, briefLimits.focusItems);
  const openingThread = cleanText(args.openingThread, briefLimits.openingThread);
  const openingLine = cleanText(args.openingLine, briefLimits.openingLine);
  if (focus.length === 0 || !openingLine) return null;
  return { focus, openingThread, openingLine };
}

const section = (title, lines) => `${title}:\n${lines.length ? lines.join("\n") : "(none)"}`;

export function buildBriefMessage({
  conversationDate,
  transcript,
  trimmed,
  previous,
  followUps,
  questions,
  topEntities,
}) {
  const previousLines = previous
    ? [
        `Opening thread (Lumen asked this at the start of the conversation that just ended): ${previous.openingThread || "(none: the greeting asked nothing specific)"}`,
        ...(Array.isArray(previous.focus) ? previous.focus.map((item) => `- ${item}`) : []),
      ]
    : [];
  return [
    `CONVERSATION DATE: ${conversationDate}`,
    section("PREVIOUS BRIEF (background: carry open threads into focus until settled)", previousLines),
    section(
      "QUESTIONS LUMEN PLANNED TO ASK, NOT YET ANSWERED",
      followUps.map((item) => `- ${item}`),
    ),
    section(
      "OPEN QUESTIONS ABOUT THINGS IN THEIR LIFE",
      questions.map((item) => `- ${item.name}: ${item.questions.join(" / ")}`),
    ),
    section(
      "MOST MENTIONED PEOPLE AND TOPICS",
      topEntities.map((item) => `- ${item.name} (${item.type})`),
    ),
    `CONVERSATION JUST ENDED (oldest first; "You" is the person, "Lumen" is the companion)${
      trimmed ? "\n(The start of a long conversation was left out.)" : ""
    }:\n${transcript}`,
  ].join("\n\n");
}
