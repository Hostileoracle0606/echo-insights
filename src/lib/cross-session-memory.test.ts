import { describe, expect, it, vi } from "vitest";

vi.mock("./supabase/browser", () => ({ supabase: {} }));

import { withEarlierSessions } from "./cross-session-memory";
import { compileExtractionContext } from "./extraction-context";
import { mergeExtraction } from "./journal-store";
import type { JournalState } from "./journal-types";
import type { NotebookChange } from "./notebook-commit";

type ApplyTurn = Extract<NotebookChange, { kind: "applyTurn" }>;
const empty: JournalState = { entries: [], entities: {}, relations: {}, followUps: [], askedQuestions: [] };
const userGraph = {
  entities: [
    { id: "postcards", name: "postcards", type: "project", description: "Postcards I collect", mentions: 4, firstSeen: "2023-08-11", lastSeen: "2023-08-11" },
    { id: "felix-navarro", name: "Felix Navarro", type: "person", description: "Physical therapist at Saint Corin", mentions: 2, firstSeen: "2023-08-11", lastSeen: "2023-08-11" },
  ],
  relations: [{ id: "felix-navarro__works_at__saint-corin", source: "felix-navarro", target: "saint-corin", label: "works_at" }],
};

describe("withEarlierSessions: extraction sees the user's memory from earlier sessions", () => {
  it("adds earlier-session entities to a read-only view; the session's own record wins", () => {
    const notebook: JournalState = { ...empty, entities: { postcards: { id: "postcards", name: "postcards", type: "project", description: "Today's note", metadata: {}, mentions: 1, firstSeen: "x", lastSeen: "x" } } };
    const { contextState, known } = withEarlierSessions(notebook, userGraph);
    expect(contextState.entities.postcards.description).toBe("Today's note");
    expect(contextState.entities["felix-navarro"]).toMatchObject({ name: "Felix Navarro", type: "person" });
    expect(known["felix-navarro"].description).toBe("Physical therapist at Saint Corin");
    // A relation whose endpoint isn't in the view is left out (it couldn't be shown by name).
    expect(Object.keys(contextState.relations)).toEqual([]);
    expect(notebook.entities["felix-navarro"]).toBeUndefined();
  });

  it("puts an earlier-session person the user names into the extraction prompt", () => {
    const { contextState } = withEarlierSessions(empty, userGraph);
    const compiled = compileExtractionContext({
      transcript: "Felix Navarro invited me to his birthday dinner on Friday.",
      state: contextState, retrieval: { entities: [], relations: [], entries: [], seeds: [], context: "" } as never,
      recentTurns: [], budget: 1800,
    });
    expect(compiled.existingEntities.map((e) => e.name)).toContain("Felix Navarro");
  });
});

describe("mergeExtraction with earlier-session memory", () => {
  it("declares an earlier-session endpoint with its known record, not as a plain 'other'", () => {
    const { known } = withEarlierSessions(empty, userGraph);
    const change = mergeExtraction(empty, "Felix invited me to dinner.", {
      entities: [{ name: "birthday dinner", type: "event" }],
      relations: [{ source: "Felix Navarro", target: "birthday dinner", label: "invited_to" }],
    }, { known }).change as ApplyTurn;
    expect(change.entities.find((e) => e.id === "felix-navarro")).toMatchObject({
      name: "Felix Navarro", type: "person", description: "Physical therapist at Saint Corin",
    });
  });

  it("an extracted entity reusing an earlier name keeps the known type when the model gives none", () => {
    const { known } = withEarlierSessions(empty, userGraph);
    const change = mergeExtraction(empty, "I've added 25 new postcards.", {
      entities: [{ name: "postcards", type: "other", description: "25 new since I restarted" }],
      relations: [],
    }, { known }).change as ApplyTurn;
    expect(change.entities.find((e) => e.id === "postcards")).toMatchObject({ type: "project", description: "25 new since I restarted" });
  });

  it("without known memory, behaviour is unchanged (plain 'other' endpoint)", () => {
    const change = mergeExtraction(empty, "x", {
      entities: [], relations: [{ source: "Felix Navarro", target: "birthday dinner", label: "invited_to" }],
    }).change as ApplyTurn;
    expect(change.entities.find((e) => e.id === "felix-navarro")).toMatchObject({ type: "other" });
  });
});
