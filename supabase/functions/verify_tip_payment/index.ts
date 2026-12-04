// POST /functions/v1/verify_tip_payment   (signed-in customer)
//   { razorpay_order_id, razorpay_payment_id, razorpay_signature }  after Checkout succeeds
//   { razorpay_order_id }                                           after a failure / cancel, or to re-check
//
// The app's word is never trusted:
//   - a checkout signature, when given, must match HMAC(order|payment, key secret);
//   - the payment's real status, order and amount are then fetched from
//     Razorpay by the server; only "captured" with the right amount is paid.
// Marking paid is idempotent in the database, so a retry or the webhook
// arriving first never credits the rider twice.
import { corsHeaders, dbError, fail, json, razorpayConfig, requireUser, serviceClient } from '../_shared/http.ts';
import { basicAuthHeader, classifyPayment, type RazorpayPayment, verifyCheckoutSignature } from '../_shared/razorpay.ts';

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders });
  if (req.method !== 'POST') return fail('METHOD_NOT_ALLOWED', 'Use POST.', 405);

  const user = await requireUser(req);
  if (!user) return fail('SIGN_IN_REQUIRED', 'Please sign in.', 401);
  const cfg = razorpayConfig();
  if (cfg instanceof Response) return cfg;

  let body: { razorpay_order_id?: string; razorpay_payment_id?: string; razorpay_signature?: string };
  try { body = await req.json(); } catch { return fail('BAD_REQUEST', 'Invalid request.'); }
  const orderId = body.razorpay_order_id;
  if (!orderId) return fail('BAD_REQUEST', 'razorpay_order_id is required.');

  const db = serviceClient();
  const { data: tip } = await db.from('tips')
    .select('id, customer_id, amount_paise, status, transaction_mode')
    .eq('razorpay_order_id', orderId).maybeSingle();
  if (!tip || tip.customer_id !== user.id) return fail('TIP_NOT_FOUND', 'This tip payment was not found.', 404);
  if (tip.status === 'paid') return json({ ok: true, status: 'paid', tip_id: tip.id, test_mode: tip.transaction_mode === 'test' });

  if (body.razorpay_payment_id || body.razorpay_signature) {
    const valid = await verifyCheckoutSignature(orderId, body.razorpay_payment_id ?? '', body.razorpay_signature ?? '', cfg.keySecret);
    if (!valid) return fail('SIGNATURE_INVALID', 'The payment could not be verified.', 400);
  }

  const auth = { Authorization: basicAuthHeader(cfg.keyId, cfg.keySecret) };
  const listRes = await fetch(`https://api.razorpay.com/v1/orders/${encodeURIComponent(orderId)}/payments`, { headers: auth });
  if (!listRes.ok) {
    console.error('Razorpay payments lookup failed', listRes.status);
    return fail('GATEWAY_ERROR', 'Could not confirm the payment yet. Please check again in a moment.', 502);
  }
  const payments: RazorpayPayment[] = (await listRes.json()).items ?? [];
  const expected = { orderId, amountPaise: tip.amount_paise as number };

  // Prefer the payment the app reported, else any captured one, else the latest.
  const pick = payments.find((p) => p.id === body.razorpay_payment_id)
    ?? payments.find((p) => p.status === 'captured')
    ?? payments.find((p) => p.status === 'authorized')
    ?? payments[0];
  if (!pick) return json({ ok: true, status: tip.status, tip_id: tip.id, test_mode: true, note: 'No payment attempt yet.' });

  let result = classifyPayment(pick, expected);
  if (result.outcome === 'authorized') {
    // Capture it (Test Mode accounts may not auto-capture).
    const cap = await fetch(`https://api.razorpay.com/v1/payments/${encodeURIComponent(pick.id)}/capture`, {
      method: 'POST',
      headers: { ...auth, 'Content-Type': 'application/json' },
      body: JSON.stringify({ amount: expected.amountPaise, currency: 'INR' }),
    });
    const captured = await cap.json().catch(() => null);
    result = cap.ok && captured ? classifyPayment(captured, expected) : { outcome: 'pending' };
    if (result.outcome === 'authorized') result = { outcome: 'pending' };
  }

  if (result.outcome === 'mismatch') {
    console.error('Payment mismatch for tip', tip.id, result.reason);
    return fail('PAYMENT_MISMATCH', 'The payment does not match this tip. Our team will check it.', 409);
  }
  let rpc;
  if (result.outcome === 'paid') {
    rpc = await db.rpc('qb_tip_mark_paid', {
      p_razorpay_order_id: orderId, p_razorpay_payment_id: pick.id, p_amount_paise: expected.amountPaise,
      p_mode: cfg.mode, p_source: 'checkout_verify',
    });
  } else if (result.outcome === 'failed') {
    rpc = await db.rpc('qb_tip_mark_failed', { p_razorpay_order_id: orderId, p_razorpay_payment_id: pick.id, p_reason: result.reason });
  } else {
    rpc = await db.rpc('qb_tip_mark_pending', { p_razorpay_order_id: orderId, p_razorpay_payment_id: pick.id });
  }
  if (rpc.error) return dbError(rpc.error);
  return json({ ok: true, status: rpc.data.status, tip_id: tip.id, test_mode: cfg.mode === 'test' });
});
