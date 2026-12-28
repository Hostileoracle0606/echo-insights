import { assert, assertEquals } from "https://deno.land/std@0.224.0/assert/mod.ts";
import { createHandler, type PlanRow } from "./handler.ts";

const users: Record<string, { id: string; is_anonymous?: boolean }> = {
  guest: { id: "g1", is_anonymous: true },
  account: { id: "a1" },
  other: { id: "a2" },
};

function harness(rows: PlanRow[] = [], stripeFails = false) {
  const calls: { path: string; params?: Record<string, string>; key?: string }[] = [];
  const moves: string[] = [];
  const logs: Record<string, unknown>[] = [];
  const handle = createHandler({
    getUser: (token) => Promise.resolve(users[token] ?? null),
    plans: {
      find: (id) => Promise.resolve(rows.find((r) => r.user_id === id) ?? null),
      add: (user_id, customer_id) => {
        rows.push({ user_id, customer_id, status: "none" });
        return Promise.resolve();
      },
      move: (from, to) => {
        moves.push(`${from}>${to}`);
        return Promise.resolve();
      },
    },
    stripe: (_method, path, params, key) => {
      calls.push({ path, params, key });
      if (stripeFails) return Promise.reject(new Error("secret body"));
      if (path.startsWith("prices/")) {
        return Promise.resolve({ unit_amount: path.endsWith("y") ? 5999 : 999, currency: "usd" });
      }
      if (path === "customers") return Promise.resolve({ id: "cus_1" });
      return Promise.resolve({ url: "https://checkout.stripe.com/x" });
    },
    prices: { yearly: "price_y", monthly: "price_m" },
    returnUrl: "https://ref.supabase.co/functions/v1/billing",
    log: (f) => logs.push(f),
  });
  const ask = async (token: string | null, body: unknown) => {
    const res = await handle(
      new Request("https://x/billing", {
        method: "POST",
        headers: token ? { Authorization: `Bearer ${token}` } : {},
        body: JSON.stringify(body),
      }),
    );
    return { status: res.status, body: await res.json() };
  };
  return { handle, ask, calls, moves, logs };
}

const row = (user_id: string, status: string): PlanRow => ({
  user_id,
  customer_id: `cus_${user_id}`,
  status,
});

Deno.test("nobody without a valid token", async () => {
  const h = harness();
  assertEquals((await h.ask(null, { action: "plans" })).status, 401);
  assertEquals((await h.ask("forged", { action: "checkout", plan: "yearly" })).status, 401);
  assertEquals(h.calls, []);
});

Deno.test("prices are Stripe's", async () => {
  const { body } = await harness().ask("guest", { action: "plans" });
  assertEquals(body, {
    yearly: { amount: 5999, currency: "usd" },
    monthly: { amount: 999, currency: "usd" },
  });
});

Deno.test("checkout makes the guest a customer once and opens the plan asked for", async () => {
  const h = harness();
  const first = await h.ask("guest", { action: "checkout", plan: "monthly" });
  assertEquals(first.body.url, "https://checkout.stripe.com/x");
  assertEquals(h.calls[0].key, "customer-g1");
  assertEquals(h.calls[1].params?.["line_items[0][price]"], "price_m");
  assertEquals(h.calls[1].params?.customer, "cus_1");
  await h.ask("guest", { action: "checkout", plan: "yearly" });
  assertEquals(h.calls.filter((c) => c.path === "customers").length, 1);
});

Deno.test("no second subscription, and no price of the caller's own", async () => {
  const h = harness([row("a1", "active")]);
  assertEquals((await h.ask("account", { action: "checkout", plan: "yearly" })).status, 409);
  assertEquals((await h.ask("other", { action: "checkout", plan: "price_free" })).status, 400);
  assertEquals(h.calls, []);
});

Deno.test("an account takes over the plan its guest paid for", async () => {
  const h = harness([row("g1", "active")]);
  const { body } = await h.ask("account", { action: "claim", guest_token: "guest" });
  assertEquals(body, { moved: true });
  assertEquals(h.moves, ["g1>a1"]);
});

Deno.test("another account's plan cannot be taken, nor a guest take one", async () => {
  const h = harness([row("a2", "active"), row("g1", "active")]);
  assertEquals((await h.ask("account", { action: "claim", guest_token: "other" })).status, 400);
  assertEquals((await h.ask("account", { action: "claim", guest_token: "forged" })).status, 400);
  assertEquals((await h.ask("guest", { action: "claim", guest_token: "guest" })).status, 400);
  assertEquals(h.moves, []);
});

Deno.test("paid twice: the account keeps its own plan and it is flagged", async () => {
  const h = harness([row("a1", "active"), row("g1", "active")]);
  const { body } = await h.ask("account", { action: "claim", guest_token: "guest" });
  assertEquals(body, { moved: false });
  assertEquals(h.moves, []);
  assert(h.logs.some((l) => l.event === "paid_twice"));
});

Deno.test("the portal needs a customer", async () => {
  assertEquals((await harness().ask("account", { action: "portal" })).status, 404);
  assertEquals(
    (await harness([row("a1", "canceled")]).ask("account", { action: "portal" })).status,
    200,
  );
});

Deno.test("Stripe sends people back to the app", async () => {
  const { handle } = harness();
  const paid = await handle(new Request("https://x/billing?paid=1"));
  assertEquals([paid.status, paid.headers.get("Location")], [302, "lumen://billing/paid"]);
  const back = await handle(new Request("https://x/billing"));
  assertEquals(back.headers.get("Location"), "lumen://billing/back");
});

Deno.test("a Stripe failure says nothing of Stripe's", async () => {
  const h = harness([], true);
  const { status, body } = await h.ask("guest", { action: "plans" });
  assertEquals([status, body], [502, { error: "unavailable" }]);
  assert(!JSON.stringify(h.logs).includes("secret body"));
});
