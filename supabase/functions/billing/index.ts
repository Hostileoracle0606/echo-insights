import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.49.1";
import { safeLog } from "../_shared/safe-log.ts";
import { stripeClient } from "../_shared/stripe.ts";
import { createHandler, type Plans } from "./handler.ts";

// Thin entry point: the real clients. The logic and its tests: handler.ts.

const env = (name: string) => Deno.env.get(name) ?? "";
const db = createClient(env("SUPABASE_URL"), env("SUPABASE_SERVICE_ROLE_KEY"), {
  auth: { persistSession: false, autoRefreshToken: false },
});

const plans: Plans = {
  async find(userId) {
    const { data, error } = await db.from("plans").select("user_id, customer_id, status")
      .eq("user_id", userId).maybeSingle();
    if (error) throw new Error("plans_find_failed");
    return data;
  },
  async add(userId, customerId) {
    const { error } = await db.from("plans").insert({ user_id: userId, customer_id: customerId });
    // 23505: the other half of a double tap got there first.
    if (error && error.code !== "23505") throw new Error("plans_add_failed");
  },
  async move(from, to) {
    const { error } = await db.rpc("move_plan", { p_from: from, p_to: to });
    if (error) throw new Error("plans_move_failed");
  },
};

serve(createHandler({
  async getUser(token) {
    const { data, error } = await db.auth.getUser(token);
    return error || !data.user ? null : data.user;
  },
  plans,
  stripe: stripeClient(env("STRIPE_SECRET_KEY")),
  prices: { yearly: env("STRIPE_PRICE_YEARLY"), monthly: env("STRIPE_PRICE_MONTHLY") },
  returnUrl: `${env("SUPABASE_URL")}/functions/v1/billing`,
  log: (fields) => safeLog("billing", fields),
}));
