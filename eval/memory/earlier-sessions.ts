// LM-130 for the memory eval replay only (eval/memory/replay.ts). The web wiring was reverted in 684371a
// (the MVP is iOS only; the app does this in lib/). Kept here so the replay still models the iOS app.
//
// LM-130: extraction sees the user's memory from earlier sessions.
//
// Each conversation is its own notebook, so the extractor used to see only the session it was in, and a
// person or thing from an earlier session ("Felix Navarro", "postcards") came back as a duplicate with a
// slightly different name. This merges the user's merged memory (get_user_graph) into a read-only view the
// extractor and its retrieval see. The notebook's own records win on conflict, and nothing here is saved:
// mergeExtraction still writes only to the session's notebook, using `known` to declare an earlier-session
// entity with its real name, type and description when this turn refers to it.
import type { Entity, EntityType, JournalState, Relation } from "@/lib/journal-types";

type UserGraph = {
  entities?: Array<{ id: string; name: string; type?: string; description?: string | null; mentions?: number; firstSeen?: string; lastSeen?: string }>;
  relations?: Array<{ id: string; source: string; target: string; label: string }>;
};

export function withEarlierSessions(notebook: JournalState, userGraph: UserGraph | null | undefined): {
  contextState: JournalState;
  known: Record<string, Entity>;
} {
  const known: Record<string, Entity> = {};
  for (const e of userGraph?.entities ?? []) {
    if (!e?.id || !e?.name) continue;
    known[e.id] = {
      id: e.id, name: e.name, type: (e.type ?? "other") as EntityType,
      ...(e.description ? { description: e.description } : {}),
      metadata: {}, mentions: e.mentions ?? 1, firstSeen: e.firstSeen ?? "", lastSeen: e.lastSeen ?? "",
    };
  }
  const entities: Record<string, Entity> = { ...known, ...notebook.entities };
  const relations: Record<string, Relation> = {};
  for (const r of userGraph?.relations ?? []) {
    if (!entities[r.source] || !entities[r.target]) continue;
    relations[r.id] = { id: r.id, source: r.source, target: r.target, label: r.label, metadata: {}, createdAt: "" };
  }
  Object.assign(relations, notebook.relations);
  return { contextState: { ...notebook, entities, relations }, known };
}
