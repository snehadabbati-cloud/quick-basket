// Live Phase 2 (tips + rider earnings) check against YOUR Supabase project,
// after 20261204000000_tips_and_rider_earnings.sql is applied and the three
// Edge Functions are deployed with the Razorpay TEST MODE secrets.
//
// The staff login acts as the customer of test orders. No real money moves:
// a Razorpay Test Mode order is created but never paid. The actual payment
// (success / failure / cancel) is tested by hand in the app - see the guide.
//
// Command Prompt, from this folder:
//   set STAFF_EMAIL=manager@quickbasket.com
//   set STAFF_PASSWORD=...
//   node live_tips_check.js
const fs = require('fs');
const path = require('path');

const cfg = fs.readFileSync(path.resolve(__dirname, '../../../lib/core/config/supabase_config.dart'), 'utf8');
const URL = process.env.SUPABASE_URL || cfg.match(/defaultValue:\s*'(https:\/\/[^']+)'/)[1];
const ANON = process.env.SUPABASE_ANON_KEY || cfg.match(/defaultValue:\s*'(eyJ[^']+)'/)[1];

let pass = 0, fail = 0;
const check = (name, cond, extra = '') => {
  cond ? pass++ : fail++;
  console.log(`${cond ? 'PASS' : 'FAIL'}  ${name}${extra ? '  — ' + extra : ''}`);
};
async function call(method, p, body, token, headers = {}) {
  const r = await fetch(URL + p, {
    method,
    headers: { apikey: ANON, Authorization: `Bearer ${token || ANON}`, 'Content-Type': 'application/json', Prefer: 'return=representation', ...headers },
    body: body == null ? undefined : (typeof body === 'string' ? body : JSON.stringify(body)),
  });
  const text = await r.text();
  let json; try { json = JSON.parse(text); } catch { json = text; }
  return { status: r.status, ok: r.ok, json };
}
const msg = (res) => `${res.status} ${res.json && (res.json.code || '')} ${res.json && (res.json.message || res.json.error_description || res.json.msg || '')}`.trim();
const fn = (name, body, token) => call('POST', `/functions/v1/${name}`, body, token);

(async () => {
  const email = (process.env.STAFF_EMAIL || '').trim(), password = (process.env.STAFF_PASSWORD || '').trim();
  if (!email || !password) throw new Error('Set STAFF_EMAIL and STAFF_PASSWORD.');
  const login = await call('POST', '/auth/v1/token?grant_type=password', { email, password });
  if (!login.ok) throw new Error('Staff login failed: ' + msg(login));
  const staff = login.json.access_token;

  const probe = await call('POST', '/rest/v1/rpc/my_rider_earnings', {}, staff);
  if (probe.status === 404) throw new Error('Phase 2 migration is not applied yet (my_rider_earnings missing).');

  const variant = (await call('GET', '/rest/v1/product_variants?sku=eq.VAR-6-1&select=id,selling_price')).json[0];
  const rider = (await call('GET', '/rest/v1/delivery_partners?select=id,name&limit=1', null, staff)).json[0];
  const place = (extra) => call('POST', '/rest/v1/rpc/place_order', {
    p_order: { payment_method: 'cod', item_total: Number(variant.selling_price), delivery_instructions: 'LIVE TIPS TEST - safe to ignore', ...extra },
    p_items: [{ variant_id: variant.id, quantity: 1 }],
  }, staff);
  const deliver = (id) => call('PATCH', `/rest/v1/orders?id=eq.${id}`, {
    ...(rider ? { rider_id: rider.id, rider_name: rider.name } : {}),
    order_status: 'delivered', delivery_stage: 'delivered', picked_up_at: new Date().toISOString(), delivered_at: new Date().toISOString(),
  }, staff);

  // ---- Database: checkout tips and protections
  const bigTip = await place({ tip_amount: 501 });
  check('Checkout tips above ₹500 are refused', !bigTip.ok && /INVALID_TIP/.test(JSON.stringify(bigTip.json)), msg(bigTip));
  const placed = await place({ tip_amount: 20 });
  if (!placed.ok) throw new Error('Could not place the test order: ' + msg(placed));
  const id = placed.json.id;
  check('The checkout tip is saved on the order', Number(placed.json.tip_amount) === 20, JSON.stringify(placed.json.tip_amount));
  const edit = await call('PATCH', `/rest/v1/orders?id=eq.${id}`, { tip_amount: 400 }, staff);
  check('The checkout tip cannot be edited afterwards (even by staff)', !edit.ok && /ORDER_FIELD_PROTECTED/.test(JSON.stringify(edit.json)), msg(edit));
  const markPaid = await call('POST', '/rest/v1/rpc/qb_tip_mark_paid',
    { p_razorpay_order_id: 'order_x', p_razorpay_payment_id: 'pay_x', p_amount_paise: 2000, p_mode: 'test', p_source: 'x' }, staff);
  check('Apps cannot mark a tip paid (server only)', !markPaid.ok, msg(markPaid));
  const prep = await call('POST', '/rest/v1/rpc/qb_tip_prepare', { p_customer: login.json.user.id, p_order_id: id, p_amount_rupees: 20, p_mode: 'test' }, staff);
  check('Apps cannot open tip payments directly (Edge Function only)', !prep.ok, msg(prep));
  const ins = await call('POST', '/rest/v1/rider_earnings_ledger', { rider_id: rider && rider.id, entry_type: 'post_delivery_tip', amount_paise: 99999, transaction_mode: 'live', is_real_money: true }, staff);
  check('Nobody writes the earnings ledger directly', !ins.ok, msg(ins));
  const insTip = await call('POST', '/rest/v1/tips', { order_id: id, kind: 'post_delivery', amount_paise: 100, status: 'paid', transaction_mode: 'test', gateway: 'razorpay' }, staff);
  check('Nobody writes tips directly', !insTip.ok, msg(insTip));

  // ---- Edge Functions before delivery
  const noAuth = await fn('create_tip_order', { order_id: id, amount: 20 });
  check('create_tip_order refuses callers without a login', noAuth.status === 401, msg(noAuth));
  const early = await fn('create_tip_order', { order_id: id, amount: 20 }, staff);
  if (early.status === 404) throw new Error('Edge Functions are not deployed yet (create_tip_order returned 404).');
  if (early.json && early.json.code === 'PAYMENTS_NOT_CONFIGURED') throw new Error('Razorpay secrets are not set (RAZORPAY_KEY_ID / RAZORPAY_KEY_SECRET).');
  check('An order cannot be tipped before delivery', early.status === 409 && early.json.code === 'TIP_NOT_ALLOWED', msg(early));

  const delivered = await deliver(id);
  check('Test order marked delivered', delivered.ok && delivered.json.length === 1, msg(delivered));
  const state1 = (await call('POST', '/rest/v1/rpc/my_order_tip', { p_order_id: id }, staff)).json;
  check('On delivery the cash checkout tip is collected', state1.checkout_tip && state1.checkout_tip.status === (rider ? 'collected' : 'awaiting_delivery')
        && state1.checkout_tip.transaction_mode === 'cash', JSON.stringify(state1.checkout_tip));

  // ---- Post-delivery tip through Razorpay Test Mode (never paid)
  const tooMuch = await fn('create_tip_order', { order_id: id, amount: 501 }, staff);
  check('Post-delivery tips above ₹500 are refused', tooMuch.status === 400 && tooMuch.json.code === 'INVALID_TIP', msg(tooMuch));
  const decimal = await fn('create_tip_order', { order_id: id, amount: 10.5 }, staff);
  check('Tips must be whole rupees', decimal.status === 400, msg(decimal));
  if (!rider) {
    console.log('SKIP  Razorpay order checks — no delivery partner in the database');
  } else {
    const first = await fn('create_tip_order', { order_id: id, amount: 30 }, staff);
    check('A Razorpay TEST MODE order is created by the server', first.ok && first.json.test_mode === true
          && /^rzp_test_/.test(first.json.key_id) && /^order_/.test(first.json.razorpay_order_id) && first.json.amount_paise === 3000, msg(first));
    check('The response never contains the secret key', !JSON.stringify(first.json).toLowerCase().includes('secret'));
    const second = await fn('create_tip_order', { order_id: id, amount: 20 }, staff);
    check('Changing the amount opens a new attempt', second.ok && second.json.razorpay_order_id !== first.json.razorpay_order_id, msg(second));
    const tips = (await call('GET', `/rest/v1/admin_tips?order_id=eq.${id}&kind=eq.post_delivery&select=status,amount,transaction_mode&order=created_at`, null, staff)).json;
    check('…and the old one is superseded (one open attempt only)', tips.length === 2 && tips[0].status === 'cancelled' && tips[1].status === 'created'
          && tips.every(t => t.transaction_mode === 'test'), JSON.stringify(tips));

    const forged = await fn('verify_tip_payment', { razorpay_order_id: second.json.razorpay_order_id, razorpay_payment_id: 'pay_FAKE123', razorpay_signature: 'deadbeef' }, staff);
    check('A forged payment success (bad signature) is refused', forged.status === 400 && forged.json.code === 'SIGNATURE_INVALID', msg(forged));
    const sync = await fn('verify_tip_payment', { razorpay_order_id: second.json.razorpay_order_id }, staff);
    check('Re-checking an unpaid attempt asks Razorpay and reports it unpaid', sync.ok && sync.json.status === 'created', msg(sync));
    const state2 = (await call('POST', '/rest/v1/rpc/my_order_tip', { p_order_id: id }, staff)).json;
    check('Nothing is marked paid without a verified payment', state2.eligible === true && (!state2.post_delivery_tip || state2.post_delivery_tip.status !== 'paid'),
          JSON.stringify(state2.post_delivery_tip));
    const otherUser = await fn('verify_tip_payment', { razorpay_order_id: second.json.razorpay_order_id }, ANON);
    check('Another caller cannot check this tip', !otherUser.ok, msg(otherUser));
  }

  const hook = await call('POST', '/functions/v1/razorpay_webhook', JSON.stringify({ event: 'payment.captured', payload: {} }), ANON,
    { 'X-Razorpay-Signature': 'deadbeef' });
  check('The webhook refuses requests without a valid Razorpay signature', hook.status === 401 || hook.status === 503, msg(hook));
  if (hook.status === 503) console.log('NOTE  RAZORPAY_WEBHOOK_SECRET is not set yet - set it before testing webhooks.');

  const ledger = await call('POST', '/rest/v1/rpc/my_rider_earnings', {}, staff);
  check('Staff (not a rider) cannot read a rider earnings summary', !ledger.ok && /NOT_A_RIDER/.test(JSON.stringify(ledger.json)), msg(ledger));

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exitCode = fail ? 1 : 0;
})().catch(e => { console.error('Live tips check failed:', e.message); process.exitCode = 1; });
