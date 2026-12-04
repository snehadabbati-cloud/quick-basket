// HTTP + Supabase helpers for the Edge Functions (Deno).
import { createClient, type SupabaseClient, type User } from 'jsr:@supabase/supabase-js@2';
import { modeFromKeyId, type Mode } from './razorpay.ts';

export const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

export function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), { status, headers: { ...corsHeaders, 'Content-Type': 'application/json' } });
}

export function fail(code: string, message: string, status = 400): Response {
  return json({ ok: false, code, message }, status);
}

/** Service-role client: bypasses RLS; only used for the qb_tip_* functions. */
export function serviceClient(): SupabaseClient {
  return createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
}

/** The signed-in user from the request's JWT (verified by Supabase Auth). */
export async function requireUser(req: Request): Promise<User | null> {
  const auth = req.headers.get('Authorization') ?? '';
  const token = auth.replace(/^Bearer\s+/i, '');
  if (!token) return null;
  const { data, error } = await serviceClient().auth.getUser(token);
  if (error || !data?.user) return null;
  return data.user;
}

export interface RazorpayConfig {
  keyId: string;
  keySecret: string;
  mode: Mode;
}

/**
 * Razorpay keys come only from Edge Function secrets. Live keys are refused
 * until Live Mode is separately approved (the database refuses them too).
 */
export function razorpayConfig(): RazorpayConfig | Response {
  const keyId = Deno.env.get('RAZORPAY_KEY_ID') ?? '';
  const keySecret = Deno.env.get('RAZORPAY_KEY_SECRET') ?? '';
  const mode = modeFromKeyId(keyId);
  if (!keyId || !keySecret || !mode) {
    return fail('PAYMENTS_NOT_CONFIGURED', 'Online tipping is not set up yet.', 503);
  }
  if (mode !== 'test') {
    return fail('LIVE_MODE_DISABLED', 'Razorpay Live Mode is not enabled. Only Test Mode is allowed.', 503);
  }
  return { keyId, keySecret, mode };
}

/** Maps a database error raised by the qb_tip_* functions to a response. */
export function dbError(e: { message?: string; details?: string } | null): Response {
  const code = (e?.message ?? 'ERROR').trim();
  const known: Record<string, number> = {
    NOT_YOUR_ORDER: 403, TIP_NOT_ALLOWED: 409, TIP_WINDOW_CLOSED: 409, TIP_ALREADY_PAID: 409,
    TIP_PAYMENT_PENDING: 409, INVALID_TIP: 400, LIVE_MODE_DISABLED: 503, TIP_NOT_FOUND: 404,
    TIP_AMOUNT_MISMATCH: 409, TIP_MODE_MISMATCH: 409,
  };
  if (code in known) return fail(code, e?.details || code, known[code]);
  console.error('database error', e);
  return fail('ERROR', 'Something went wrong. Please try again.', 500);
}
