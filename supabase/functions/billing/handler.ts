// Lumen's plans, sold on Stripe's own page. Who is asking comes only from the
// verified JWT. Actions: plans, checkout, portal, claim. A GET is Stripe
// sending the person back from its page: it hands them to the app.

import { LIVE_STATUSES, type Stripe } from "../_shared/stripe.ts";

export interface User {
  id: string;
  is_anonymous?: boolean;
}

export interface PlanRow {
  user_id: string;
  customer_id: string;
  status: string;
}

export interface Plans {
  find(userId: string): Promise<PlanRow | null>;
  add(userId: string, customerId: string): Promise<void>;
  /** Gives `from`'s row to `to`, replacing a row of `to`'s without a live plan. */
  move(from: string, to: string): Promise<void>;
}

export interface Deps {
  getUser: (token: string) => Promise<User | null>;
  plans: Plans;
  stripe: Stripe;
  prices: { yearly: string; monthly: string };
  /** Where Stripe sends people back: this function's public address. */
  returnUrl: string;
  log: (fields: Record<string, unknown>) => void;
}

const json = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json", "Cache-Control": "no-store" },
  });

const live = (row: PlanRow | null) => row !== null && LIVE_STATUSES.includes(row.status);

export function createHandler(deps: Deps): (req: Request) => Promise<Response> {
  async function price(id: string) {
    const p = await deps.stripe("GET", `prices/${id}`);
    return { amount: p.unit_amount, currency: p.currency };
  }

  async function customerOf(user: User): Promise<string> {
    const row = await deps.plans.find(user.id);
    if (row) return row.customer_id;
    // The key makes a double tap one customer, not two.
    const customer = await deps.stripe(
      "POST",
      "customers",
      { "metadata[user_id]": user.id },
      `customer-${user.id}`,
    );
    await deps.plans.add(user.id, String(customer.id));
    return String(customer.id);
  }

  async function checkout(user: User, plan: unknown): Promise<Response> {
    const priceId = plan === "yearly"
      ? deps.prices.yearly
      : plan === "monthly"
      ? deps.prices.monthly
      : null;
    if (!priceId) return json(400, { error: "bad_request" });
    if (live(await deps.plans.find(user.id))) return json(409, { error: "already_has_plan" });
    const session = await deps.stripe("POST", "checkout/sessions", {
      mode: "subscription",
      customer: await customerOf(user),
      "line_items[0][price]": priceId,
      "line_items[0][quantity]": "1",
      success_url: `${deps.returnUrl}?paid=1`,
      cancel_url: deps.returnUrl,
    });
    deps.log({ ok: true, event: "checkout" });
    return json(200, { url: session.url });
  }

  async function portal(user: User): Promise<Response> {
    const row = await deps.plans.find(user.id);
    if (!row) return json(404, { error: "no_plan" });
    const session = await deps.stripe("POST", "billing_portal/sessions", {
      customer: row.customer_id,
      return_url: deps.returnUrl,
    });
    return json(200, { url: session.url });
  }

  /** The guest who paid has made (or signed in to) an account. */
  async function claim(user: User, guestToken: unknown): Promise<Response> {
    if (user.is_anonymous || typeof guestToken !== "string" || !guestToken) {
      return json(400, { error: "bad_request" });
    }
    const guest = await deps.getUser(guestToken);
    if (!guest) return json(400, { error: "bad_guest" });
    // Only a guest's plan can be taken along, never another account's.
    if (!guest.is_anonymous || guest.id === user.id) return json(400, { error: "bad_guest" });
    const theirs = await deps.plans.find(guest.id);
    if (!theirs) return json(200, { moved: false });
    if (live(await deps.plans.find(user.id))) {
      // Paid twice: someone has to refund one by hand.
      if (live(theirs)) deps.log({ ok: false, event: "paid_twice", userId: user.id });
      return json(200, { moved: false });
    }
    await deps.plans.move(guest.id, user.id);
    deps.log({ ok: true, event: "claim" });
    return json(200, { moved: true });
  }

  return async (req) => {
    if (req.method === "GET") {
      const paid = new URL(req.url).searchParams.has("paid");
      return new Response(null, {
        status: 302,
        headers: { Location: paid ? "lumen://billing/paid" : "lumen://billing/back" },
      });
    }
    if (req.method !== "POST") return json(405, { error: "method_not_allowed" });
    try {
      const token = /^Bearer\s+(\S+)$/i.exec(req.headers.get("Authorization") ?? "")?.[1];
      const user = token ? await deps.getUser(token) : null;
      if (!user) return json(401, { error: "unauthorized" });
      const body = await req.json().catch(() => ({}));
      switch (body?.action) {
        case "plans": {
          const [yearly, monthly] = await Promise.all([
            price(deps.prices.yearly),
            price(deps.prices.monthly),
          ]);
          return json(200, { yearly, monthly });
        }
        case "checkout":
          return await checkout(user, body.plan);
        case "portal":
          return await portal(user);
        case "claim":
          return await claim(user, body.guest_token);
        default:
          return json(400, { error: "bad_request" });
      }
    } catch (e) {
      deps.log({ ok: false, error: e instanceof Error ? e.name : "unknown" });
      return json(502, { error: "unavailable" });
    }
  };
}
