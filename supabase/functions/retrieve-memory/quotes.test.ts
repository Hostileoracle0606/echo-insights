import { assertEquals } from "https://deno.land/std@0.224.0/assert/mod.ts";
import { selectQuotes } from "./quotes.ts";

// MVP: a sealed journal entry keeps its entity links but not its words, so
// get_entity_mentions returns it with an empty excerpt. It must be skipped,
// not turned into an empty quote, and never fail the request.
const mention = (entryId: string, excerpt: string, createdAt = "2026-12-01T00:00:00Z") => ({
  entryId,
  notebookId: "nb-old",
  notebookTitle: "Untitled",
  createdAt,
  excerpt,
  turnId: null,
  spokenAt: null,
});

Deno.test("selectQuotes skips a sealed entry's empty excerpt", () => {
  assertEquals(selectQuotes([[mention("e1", "")]], "nb-now"), []);
});

Deno.test("selectQuotes skips a whitespace-only excerpt", () => {
  assertEquals(selectQuotes([[mention("e1", "   \n ")]], "nb-now"), []);
});

Deno.test("selectQuotes keeps the readable quotes beside empty ones", () => {
  const quotes = selectQuotes(
    [[mention("sealed", ""), mention("old", "I said the CI fix was next", "2026-11-01T00:00:00Z")]],
    "nb-now",
  );
  assertEquals(quotes.map((q) => q.entryId), ["old"]);
});
