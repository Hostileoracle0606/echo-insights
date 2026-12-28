import { assertEquals } from "https://deno.land/std@0.224.0/assert/mod.ts";
import type { PlanState } from "../_shared/stripe.ts";
import { createHandler } from "./handler.ts";

const NOW = 1_800_000_000;
const SECRET = "whsec_test";

async function sign(body: string, secret = SECRET, t = NOW) {
  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const mac = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(`${t}.${body}`));
  const hex = [...new Uint8Array(mac)].map((b) => b.toString(16).padStart(2, "0")).join("");
  return `t=${t},v1=${"0".repeat(64)},v1=${hex}`;
}

function harness(opts: { secret?: string; saveFails?: boolean } = {}) {
  const saved: [string, PlanState][] = [];
  const asked: string[] = [];
  const handle = createHandler({
    secret: opts.secret ?? SECRET,
    stripe: (_m, path) => {
      asked.push(path);
      return Promise.resolve({
        id: "sub_1",
        customer: "cus_1",
        status: "active",
        current_period_end: NOW,
      });
    },
    save: (customer, state) => {
      if (opts.saveFails) return Promise.reject(new Error("db"));
      saved.push([customer, state]);
      return Promise.resolve();
    },
    now: () => NOW * 1000,
    log: () => {},
  });
  const send = async (event: unknown, signature?: string) => {
    const body = JSON.stringify(event);
    const res = await handle(
      new Request("https://x", {
        method: "POST",
        body,
        headers: { "Stripe-Signature": signature ?? await sign(body) },
      }),
    );
    return res.status;
  };
  return { send, saved, asked };
}

const paid = {
  type: "checkout.session.completed",
  data: { object: { id: "cs_1", subscription: "sub_1" } },
};

Deno.test("a paid checkout saves what Stripe says now, not what the event says", async () => {
  const h = harness();
  assertEquals(await h.send(paid), 200);
  assertEquals(h.asked, ["subscriptions/sub_1"]);
  assertEquals(h.saved, [["cus_1", {
    subscription_id: "sub_1",
    status: "active",
    current_period_end: new Date(NOW * 1000).toISOString(),
  }]]);
});

Deno.test("renewals and cancellations too; other events are let by", async () => {
  const h = harness();
  await h.send({ type: "customer.subscription.deleted", data: { object: { id: "sub_1" } } });
  assertEquals(h.saved.length, 1);
  assertEquals(await h.send({ type: "invoice.paid", data: { object: { id: "in_1" } } }), 200);
  assertEquals(h.saved.length, 1);
});

Deno.test("only Stripe is believed", async () => {
  const h = harness();
  const body = JSON.stringify(paid);
  assertEquals(await h.send(paid, ""), 400);
  assertEquals(await h.send(paid, "t=abc,v1=00"), 400);
  assertEquals(await h.send(paid, await sign(body, "whsec_other")), 400);
  assertEquals(await h.send(paid, await sign(`${body} `)), 400);
  assertEquals(await h.send(paid, await sign(body, SECRET, NOW - 301)), 400);
  assertEquals(h.saved, []);
});

Deno.test("no secret set: nothing is believed", async () => {
  const h = harness({ secret: "" });
  assertEquals(await h.send(paid, `t=${NOW},v1=00`), 400);
});

Deno.test("a failed save is asked for again", async () => {
  assertEquals(await harness({ saveFails: true }).send(paid), 500);
});
