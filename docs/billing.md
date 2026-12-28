# Plans and payment (Stripe)

The first conversation is free and needs no account. After its card, the app offers a yearly and a monthly plan, sold on Stripe's own page in Safari. The app never sees a card number, and it takes the server's word, not the browser's, for what was paid.

Billing is **off** unless the build says `BILLING_ENABLED=true`. Off, the first conversation leads straight to making an account.

## How it works

1. The app signs in anonymously for the first conversation. A payment hangs on that guest.
2. `billing` (`checkout`) makes a Stripe customer and a Checkout page. Stripe sends the person back through `billing` to `lumen://billing/paid`.
3. `stripe-webhook` reads the subscription back from Stripe and saves its status in `plans`. Only this gives access.
4. After sign-up the app calls `billing` (`claim`), which moves the plan from the guest to the account.
5. Deleting an account ends its subscription first. If Stripe cannot be reached, nothing is deleted and the app offers to try again.

## What to set up

Do this in Stripe's test mode first, then repeat it live.

1. In Stripe, create a product with two recurring prices, one yearly and one monthly. The app shows whatever these cost.
2. In Stripe, turn on the customer portal, with cancelling allowed ("Your plan" in Privacy opens it).
3. In Supabase, turn on anonymous sign-ins (Authentication, Sign In / Providers).
4. Set the function secrets yourself; never paste them into a chat or a file in the repo:
   - `STRIPE_SECRET_KEY`
   - `STRIPE_PRICE_YEARLY` and `STRIPE_PRICE_MONTHLY` (the `price_…` ids)
   - `STRIPE_WEBHOOK_SECRET` (from step 6)
5. Deploy in this order: the migration `20261223000000_first_run_guests_and_plans.sql`; the functions `billing`, `stripe-webhook` and `delete-account`; the Lambdas (the guest limits).
6. In Stripe, add a webhook to `https://<project ref>.supabase.co/functions/v1/stripe-webhook` for `checkout.session.completed`, `customer.subscription.created`, `customer.subscription.updated` and `customer.subscription.deleted`.
7. Build with `BILLING_ENABLED=true`, `TERMS_URL=…` and `PRIVACY_URL=…`.

Check it with Stripe's test card: pay as a guest, make an account, see "Your plan" in Privacy, cancel it in the portal, then delete the account and see the subscription end in Stripe.

## Limits to know about

- **United States only.** Plans are offered only where the App Store storefront is the US, because that is where Apple lets an app link out to pay. Elsewhere nothing asks for a plan. Selling there needs Apple's in-app purchase.
- **The plan is checked in the app, not by the Lambdas.** A changed app could talk without paying. A failed check lets people in, so a bad connection never locks out someone who paid.
- **Paid twice** (an account with a plan, and a guest who paid again) is logged as `paid_twice`; refund one by hand.
