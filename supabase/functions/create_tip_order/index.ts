// POST /functions/v1/create_tip_order   { order_id, amount }   (signed-in customer)
//
// 1. Verifies the caller's Supabase login.
// 2. The database checks the rules (owner, delivered, within 48 h, rider,
//    ₹1-₹500, one paid tip per order) and opens a tip attempt.
// 3. Creates the Razorpay order with the secret key (never sent to the app).
// Returns what Razorpay Checkout needs: public key id, order id, amount.
import { corsHeaders, dbError, fail, json, razorpayConfig, requireUser, serviceClient } from '../_shared/http.ts';
import { basicAuthHeader, parseTipRupees } from '../_shared/razorpay.ts';

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders });
  if (req.method !== 'POST') return fail('METHOD_NOT_ALLOWED', 'Use POST.', 405);

  const user = await requireUser(req);
  if (!user) return fail('SIGN_IN_REQUIRED', 'Please sign in to add a tip.', 401);
  const cfg = razorpayConfig();
  if (cfg instanceof Response) return cfg;

  let body: { order_id?: string; amount?: unknown };
  try { body = await req.json(); } catch { return fail('BAD_REQUEST', 'Invalid request.'); }
  const amount = parseTipRupees(body.amount);
  if (!body.order_id || amount === null) return fail('INVALID_TIP', 'Tips are whole rupees from ₹1 to ₹500.');

  const db = serviceClient();
  const { data: prepared, error } = await db.rpc('qb_tip_prepare', {
    p_customer: user.id, p_order_id: body.order_id, p_amount_rupees: amount, p_mode: cfg.mode,
  });
  if (error) return dbError(error);
  const tipId = prepared.tip_id as string;
  const amountPaise = prepared.amount_paise as number;

  const rz = await fetch('https://api.razorpay.com/v1/orders', {
    method: 'POST',
    headers: { Authorization: basicAuthHeader(cfg.keyId, cfg.keySecret), 'Content-Type': 'application/json' },
    body: JSON.stringify({
      amount: amountPaise,
      currency: 'INR',
      receipt: tipId,
      notes: { purpose: 'post_delivery_tip', tip_id: tipId, order_id: body.order_id, mode: cfg.mode },
    }),
  });
  const rzBody = await rz.json().catch(() => ({}));
  if (!rz.ok || !rzBody.id) {
    console.error('Razorpay order creation failed', rz.status, rzBody?.error?.description);
    await db.from('tips').update({ status: 'failed', failure_reason: 'Could not start the payment', updated_at: new Date().toISOString() })
      .eq('id', tipId).eq('status', 'created');
    return fail('GATEWAY_ERROR', 'Could not start the payment. Please try again.', 502);
  }

  const { error: attachError } = await db.rpc('qb_tip_attach_gateway_order', { p_tip_id: tipId, p_razorpay_order_id: rzBody.id });
  if (attachError) return dbError(attachError);

  return json({
    ok: true,
    tip_id: tipId,
    razorpay_order_id: rzBody.id,
    key_id: cfg.keyId, // public key id only; the secret never leaves the server
    amount_paise: amountPaise,
    currency: 'INR',
    transaction_mode: cfg.mode,
    test_mode: cfg.mode === 'test',
  });
});
