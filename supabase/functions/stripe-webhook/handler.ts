// Stripe says a subscription changed. The event only names it: its state is
// read back from Stripe, so events arriving twice or out of order do no harm.

import { planState, type PlanState, signedByStripe, type Stripe } from "../_shared/stripe.ts";

export interface Deps {
  secret: string;
  stripe: Stripe;
  save: (customerId: string, state: PlanState) => Promise<void>;
  now: () => number; // ms
  log: (fields: Record<string, unknown>) => void;
}

export function createHandler(deps: Deps): (req: Request) => Promise<Response> {
  return async (req) => {
    if (req.method !== "POST") return new Response(null, { status: 405 });
    const body = await req.text();
    const header = req.headers.get("Stripe-Signature");
    if (!deps.secret || !await signedByStripe(body, header, deps.secret, deps.now())) {
      deps.log({ ok: false, error: "bad_signature" });
      return new Response(null, { status: 400 });
    }
    try {
      const event = JSON.parse(body);
      const object = event?.data?.object ?? {};
      const id = event?.type === "checkout.session.completed"
        ? object.subscription
        : String(event?.type).startsWith("customer.subscription.")
        ? object.id
        : null;
      if (typeof id !== "string") return new Response("ignored");
      const subscription = await deps.stripe("GET", `subscriptions/${id}`);
      await deps.save(String(subscription.customer), planState(subscription));
      deps.log({ ok: true, event: "subscription" });
      return new Response("ok");
    } catch (e) {
      // Stripe sends it again.
      deps.log({ ok: false, error: e instanceof Error ? e.name : "unknown" });
      return new Response(null, { status: 500 });
    }
  };
}
