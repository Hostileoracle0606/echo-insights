import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.49.1";
import { safeLog } from "../_shared/safe-log.ts";
import { stripeClient } from "../_shared/stripe.ts";
import { createHandler } from "./handler.ts";

// Thin entry point: the real clients. The logic and its tests: handler.ts.

const env = (name: string) => Deno.env.get(name) ?? "";
const db = createClient(env("SUPABASE_URL"), env("SUPABASE_SERVICE_ROLE_KEY"), {
  auth: { persistSession: false, autoRefreshToken: false },
});

serve(createHandler({
  secret: env("STRIPE_WEBHOOK_SECRET"),
  stripe: stripeClient(env("STRIPE_SECRET_KEY")),
  async save(customerId, state) {
    // No row: the account was deleted, and its subscription cancelled with it.
    const { error } = await db.rpc("save_plan", {
      p_customer: customerId,
      p_subscription: state.subscription_id,
      p_status: state.status,
      p_period_end: state.current_period_end,
    });
    if (error) throw new Error("plans_save_failed");
  },
  now: () => Date.now(),
  log: (fields) => safeLog("stripe-webhook", fields),
}));
