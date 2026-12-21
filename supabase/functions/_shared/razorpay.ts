// Razorpay helpers shared by the Edge Functions. Pure TypeScript (Web Crypto
// only, no Deno APIs) so the same file is unit-tested with Node:
//   node supabase/tests/payments/razorpay_test.mjs

export type Mode = 'test' | 'live';

/** rzp_test_... -> 'test', rzp_live_... -> 'live', anything else -> null. */
export function modeFromKeyId(keyId: string | undefined | null): Mode | null {
  if (!keyId) return null;
  if (keyId.startsWith('rzp_test_')) return 'test';
  if (keyId.startsWith('rzp_live_')) return 'live';
  return null;
}

/** Tips are whole rupees from 1 to 500. Returns null when invalid. */
export function parseTipRupees(value: unknown): number | null {
  const n = typeof value === 'string' && value.trim() !== '' ? Number(value) : value;
  if (typeof n !== 'number' || !Number.isInteger(n) || n < 1 || n > 500) return null;
  return n;
}

export async function hmacSha256Hex(secret: string, message: string): Promise<string> {
  const enc = new TextEncoder();
  const key = await crypto.subtle.importKey('raw', enc.encode(secret), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  const sig = await crypto.subtle.sign('HMAC', key, enc.encode(message));
  return Array.from(new Uint8Array(sig)).map((b) => b.toString(16).padStart(2, '0')).join('');
}

/** Constant-time comparison of two hex strings. */
export function timingSafeEqualHex(a: string, b: string): boolean {
  if (typeof a !== 'string' || typeof b !== 'string' || a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

/** Checkout handler signature: HMAC_SHA256(order_id + "|" + payment_id, key_secret). */
export async function verifyCheckoutSignature(
  razorpayOrderId: string, razorpayPaymentId: string, signature: string, keySecret: string,
): Promise<boolean> {
  if (!razorpayOrderId || !razorpayPaymentId || !signature || !keySecret) return false;
  const expected = await hmacSha256Hex(keySecret, `${razorpayOrderId}|${razorpayPaymentId}`);
  return timingSafeEqualHex(expected, signature.toLowerCase());
}

/** Webhook signature: HMAC_SHA256(raw request body, webhook_secret). */
export async function verifyWebhookSignature(rawBody: string, signature: string | null, webhookSecret: string): Promise<boolean> {
  if (!signature || !webhookSecret) return false;
  const expected = await hmacSha256Hex(webhookSecret, rawBody);
  return timingSafeEqualHex(expected, signature.toLowerCase());
}

export interface RazorpayPayment {
  id: string;
  order_id?: string | null;
  amount?: number;
  currency?: string;
  status?: string; // created | authorized | captured | refunded | failed
  error_description?: string | null;
}

export type PaymentOutcome =
  | { outcome: 'paid' }
  | { outcome: 'authorized' }
  | { outcome: 'pending' }
  | { outcome: 'failed'; reason: string }
  | { outcome: 'mismatch'; reason: string };

/**
 * Decides what Razorpay's OWN payment record (fetched by the server, never the
 * app's word) means for a tip. Only 'captured' with the right order, amount
 * and currency counts as paid.
 */
export function classifyPayment(p: RazorpayPayment, expected: { orderId: string; amountPaise: number }): PaymentOutcome {
  if (!p || p.order_id !== expected.orderId) return { outcome: 'mismatch', reason: 'Payment belongs to a different order' };
  if (p.amount !== expected.amountPaise) return { outcome: 'mismatch', reason: 'Payment amount does not match the tip' };
  if ((p.currency ?? 'INR') !== 'INR') return { outcome: 'mismatch', reason: 'Unexpected currency' };
  switch (p.status) {
    case 'captured': return { outcome: 'paid' };
    case 'authorized': return { outcome: 'authorized' };
    case 'failed': return { outcome: 'failed', reason: p.error_description || 'Payment failed' };
    case 'refunded': return { outcome: 'mismatch', reason: 'Payment was refunded' };
    default: return { outcome: 'pending' };
  }
}

export function basicAuthHeader(keyId: string, keySecret: string): string {
  return 'Basic ' + btoa(`${keyId}:${keySecret}`);
}
