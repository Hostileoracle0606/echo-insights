import { describe, expect, it, vi } from "vitest";

vi.mock("./supabase/browser", () => ({ supabase: {} }));

import { mergeExtraction } from "./journal-store";
import type { JournalState } from "./journal-types";
import type { NotebookChange } from "./notebook-commit";

type ApplyTurn = Extract<NotebookChange, { kind: "applyTurn" }>;

const empty: JournalState = { entries: [], entities: {}, relations: {}, followUps: [], askedQuestions: [] };
const text = "My knee is sore after the long run, and Tobias says I should rest for two days.";

describe("mergeExtraction and relation endpoints the patch does not declare", () => {
  it("declares the missing endpoint so commit_notebook accepts the turn", () => {
    const change = mergeExtraction(empty, text, {
      entities: [{ name: "Tobias Wren", type: "person" }],
      relations: [{ source: "Tobias Wren", target: "Knee", label: "advised rest for" }],
    }).change as ApplyTurn;
    const declared = new Set(change.entities.map((e) => e.id));
    for (const r of change.relations) {
      expect(declared.has(r.source)).toBe(true);
      expect(declared.has(r.target)).toBe(true);
    }
    expect(change.entities.find((e) => e.id === "knee")).toMatchObject({ name: "Knee", type: "other", mentions: 1 });
    expect(change.entities.find((e) => e.id === "tobias-wren")).toMatchObject({ type: "person" });
  });

  it("reuses an endpoint already in memory instead of declaring a new one", () => {
    const first = mergeExtraction(empty, "Tobias is my physio.", {
      entities: [{ name: "Tobias Wren", type: "person", description: "My physio" }],
      relations: [],
    }).next;
    const change = mergeExtraction(first, text, {
      entities: [{ name: "Knee", type: "other" }],
      relations: [{ source: "Tobias Wren", target: "Knee", label: "advised rest for" }],
    }).change as ApplyTurn;
    expect(change.entities.find((e) => e.id === "tobias-wren")).toMatchObject({
      type: "person", description: "My physio", mentions: 2,
    });
  });
});
