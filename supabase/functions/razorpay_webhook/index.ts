// POST /functions/v1/razorpay_webhook   (called by Razorpay, not the app)
// Deploy with --no-verify-jwt: Razorpay has no Supabase login. Instead every
// request must carry a valid X-Razorpay-Signature (HMAC of the raw body with
// RAZORPAY_WEBHOOK_SECRET). Each event id is processed once.
//
// Razorpay Dashboard (Test Mode) > Webhooks:
//   URL     https://<project-ref>.supabase.co/functions/v1/razorpay_webhook
//   Events  payment.authorized, payment.captured, payment.failed, order.paid
import { fail, json, razorpayConfig, serviceClient } from '../_shared/http.ts';
import { hmacSha256Hex, verifyWebhookSignature } from '../_shared/razorpay.ts';

const BUSINESS_ERRORS = ['TIP_NOT_FOUND', 'TIP_AMOUNT_MISMATCH', 'TIP_MODE_MISMATCH'];

Deno.serve(async (req) => {
  if (req.method !== 'POST') return fail('METHOD_NOT_ALLOWED', 'Use POST.', 405);
  const secret = Deno.env.get('RAZORPAY_WEBHOOK_SECRET') ?? '';
  if (!secret) return fail('PAYMENTS_NOT_CONFIGURED', 'Webhook secret not set.', 503);
  const cfg = razorpayConfig();
  if (cfg instanceof Response) return cfg;

  const raw = await req.text();
  if (!(await verifyWebhookSignature(raw, req.headers.get('x-razorpay-signature'), secret))) {
    return fail('SIGNATURE_INVALID', 'Invalid signature.', 401);
  }

  let evt: any;
  try { evt = JSON.parse(raw); } catch { return fail('BAD_REQUEST', 'Invalid JSON.'); }
  const event: string = evt.event ?? '';
  const payment = evt.payload?.payment?.entity ?? null;
  const orderId: string | null = payment?.order_id ?? evt.payload?.order?.entity?.id ?? null;
  const paymentId: string | null = payment?.id ?? null;
  const eventId = req.headers.get('x-razorpay-event-id') ?? `body_${(await hmacSha256Hex('event-id', raw)).slice(0, 32)}`;

  const handled = ['payment.authorized', 'payment.captured', 'payment.failed', 'order.paid'];
  if (!handled.includes(event) || !orderId || !paymentId) return json({ ok: true, ignored: true });

  const db = serviceClient();
  // Only tips are paid through Razorpay in this app.
  const { data: tip } = await db.from('tips').select('id').eq('razorpay_order_id', orderId).maybeSingle();
  if (!tip) return json({ ok: true, ignored: true, reason: 'not a tip payment' });

  const { data: firstSeen, error: seenError } = await db.rpc('qb_payment_event_first_seen', {
    p_event_id: eventId, p_event: event, p_order: orderId, p_payment: paymentId, p_payload: evt,
  });
  if (seenError) return fail('ERROR', 'Could not record the event.', 500);
  if (!firstSeen) return json({ ok: true, duplicate: true });

  let rpc;
  if (event === 'payment.captured' || event === 'order.paid') {
    rpc = await db.rpc('qb_tip_mark_paid', {
      p_razorpay_order_id: orderId, p_razorpay_payment_id: paymentId, p_amount_paise: payment.amount,
      p_mode: cfg.mode, p_source: 'webhook',
    });
  } else if (event === 'payment.authorized') {
    rpc = await db.rpc('qb_tip_mark_pending', { p_razorpay_order_id: orderId, p_razorpay_payment_id: paymentId });
  } else {
    rpc = await db.rpc('qb_tip_mark_failed', {
      p_razorpay_order_id: orderId, p_razorpay_payment_id: paymentId, p_reason: payment.error_description ?? 'Payment failed',
    });
  }

  if (rpc.error) {
    const code = (rpc.error.message ?? '').trim();
    if (BUSINESS_ERRORS.includes(code)) {
      await db.rpc('qb_payment_event_result', { p_event_id: eventId, p_result: `refused: ${code}` });
      return json({ ok: true, refused: code });
    }
    // Unexpected failure: forget the event so Razorpay's retry is processed.
    await db.from('payment_events').delete().eq('event_id', eventId);
    console.error('webhook processing failed', rpc.error);
    return fail('ERROR', 'Processing failed; please retry.', 500);
  }
  await db.rpc('qb_payment_event_result', { p_event_id: eventId, p_result: JSON.stringify(rpc.data) });
  return json({ ok: true, result: rpc.data });
});
