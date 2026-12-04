# Edge Functions: Razorpay tips (TEST MODE only)

| Function | Called by | What it does |
|---|---|---|
| `create_tip_order` | customer app (signed in) | Database checks the tip rules, then creates a Razorpay order with the secret key |
| `verify_tip_payment` | customer app (signed in) | Checks the Checkout signature, then fetches the payment from Razorpay; only `captured` with the right amount marks the tip paid |
| `razorpay_webhook` | Razorpay | Signed with the webhook secret; each event processed once |

Shared checks live in `_shared/razorpay.ts` (unit tests: `node supabase/tests/payments/razorpay_test.mjs`).

Live Mode is refused twice: the functions accept only `rzp_test_` keys, and the
database has a `tips_no_live_mode` constraint. Payouts are not implemented.

## Setup

Run these in **your own** Command Prompt from the project folder. Type secrets
only into your terminal; never paste them into chat, the app or a file in git.

1. Apply `supabase/migrations/20261204000000_tips_and_rider_earnings.sql` in the
   Supabase SQL Editor.
2. Razorpay Dashboard → switch to **Test Mode** → Account & Settings →
   API Keys → Generate Test Key. Keep the Key Secret private.
3. Log in to the Supabase CLI and link the project:
   ```
   npx supabase login
   npx supabase link --project-ref <your-project-ref>
   ```
4. Set the secrets (Test Mode key only):
   ```
   npx supabase secrets set RAZORPAY_KEY_ID=rzp_test_xxxxxxxx RAZORPAY_KEY_SECRET=xxxxxxxx
   ```
5. Deploy:
   ```
   npx supabase functions deploy create_tip_order
   npx supabase functions deploy verify_tip_payment
   npx supabase functions deploy razorpay_webhook --no-verify-jwt
   ```
6. Razorpay Dashboard (Test Mode) → Webhooks → Add:
   URL `https://<your-project-ref>.supabase.co/functions/v1/razorpay_webhook`,
   a secret you make up, events `payment.authorized`, `payment.captured`,
   `payment.failed`, `order.paid`. Then:
   ```
   npx supabase secrets set RAZORPAY_WEBHOOK_SECRET=<that secret>
   ```
7. Verify: `node supabase/tests/inventory/live_tips_check.js` (with `STAFF_EMAIL` /
   `STAFF_PASSWORD` set), then pay a tip in the app with Razorpay's test
   details (UPI `success@razorpay` / `failure@razorpay`, or a test card from
   Razorpay's docs).
