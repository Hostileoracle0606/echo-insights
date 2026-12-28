// The few Stripe calls Lumen makes, over plain HTTPS. No card number, email or
// journal content passes through here, and nothing of Stripe's is logged.

/** Calls Stripe. Throws `StripeError` with the status only, never the body. */
export type Stripe = (
  method: "GET" | "POST" | "DELETE",
  path: string,
  params?: Record<string, string>,
  idempotencyKey?: string,
) => Promise<Record<string, unknown>>;

export class StripeError extends Error {
  constructor(readonly status: number) {
    super("stripe_failed");
    this.name = "StripeError";
  }
}

export function stripeClient(key: string, fetchImpl: typeof fetch = fetch): Stripe {
  return async (method, path, params, idempotencyKey) => {
    const query = params ? new URLSearchParams(params).toString() : "";
    const res = await fetchImpl(
      `https://api.stripe.com/v1/${path}${method !== "POST" && query ? `?${query}` : ""}`,
      {
        method,
        headers: {
          Authorization: `Bearer ${key}`,
          "Stripe-Version": "2024-06-20",
          ...(method === "POST" ? { "Content-Type": "application/x-www-form-urlencoded" } : {}),
          ...(idempotencyKey ? { "Idempotency-Key": idempotencyKey } : {}),
        },
        body: method === "POST" ? query : undefined,
        signal: AbortSignal.timeout(10_000),
      },
    );
    if (!res.ok) {
      await res.body?.cancel();
      throw new StripeError(res.status);
    }
    return await res.json();
  };
}

/** What the database keeps of a subscription. */
export interface PlanState {
  subscription_id: string;
  status: string;
  current_period_end: string | null;
}

export function planState(subscription: Record<string, unknown>): PlanState {
  const end = subscription.current_period_end;
  return {
    subscription_id: String(subscription.id),
    status: String(subscription.status),
    current_period_end: typeof end === "number" ? new Date(end * 1000).toISOString() : null,
  };
}

/** Statuses that let someone talk. A failed renewal is given time to be fixed. */
export const LIVE_STATUSES = ["active", "trialing", "past_due"];

/** Checks a webhook's `Stripe-Signature` over its exact body. */
export async function signedByStripe(
  body: string,
  header: string | null,
  secret: string,
  nowMs: number,
): Promise<boolean> {
  const parts = (header ?? "").split(",").map((p) => p.trim().split("="));
  const t = parts.find(([k]) => k === "t")?.[1];
  const signatures = parts.filter(([k]) => k === "v1").map(([, v]) => v);
  if (!t || !/^\d+$/.test(t) || Math.abs(nowMs / 1000 - Number(t)) > 300) return false;
  const encoder = new TextEncoder();
  const key = await crypto.subtle.importKey(
    "raw",
    encoder.encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const mac = await crypto.subtle.sign("HMAC", key, encoder.encode(`${t}.${body}`));
  const expected = [...new Uint8Array(mac)].map((b) => b.toString(16).padStart(2, "0")).join("");
  return signatures.some((given) => {
    if (given?.length !== expected.length) return false;
    let diff = 0;
    for (let i = 0; i < expected.length; i++) diff |= given.charCodeAt(i) ^ expected.charCodeAt(i);
    return diff === 0;
  });
}
