// Live Phase 0 (order security) check against YOUR Supabase project, after
// 20261201000000_order_security.sql is applied.
//
// Uses only what an outsider has (the public anon key shipped in the app) plus
// the staff login you pass in the environment, and checks that the database
// refuses what it must. It places one test order as staff, tries to tamper
// with it, then cancels it (stock is released).
//
// Run (from this folder), Command Prompt:
//   set STAFF_EMAIL=manager@quickbasket.com
//   set STAFF_PASSWORD=...
//   node live_security_check.js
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

async function call(method, p, body, token, prefer = 'return=representation') {
  const r = await fetch(URL + p, {
    method,
    headers: { apikey: ANON, Authorization: `Bearer ${token || ANON}`, 'Content-Type': 'application/json', Prefer: prefer },
    body: body ? JSON.stringify(body) : undefined,
  });
  const text = await r.text();
  let json; try { json = JSON.parse(text); } catch { json = text; }
  return { status: r.status, ok: r.ok, json };
}
const errText = (res) => `${res.status} ${res.json && (res.json.message || res.json.error_description || res.json.msg || res.json.code || res.json.error || '')}`;

(async () => {
  const email = (process.env.STAFF_EMAIL || '').trim(), password = (process.env.STAFF_PASSWORD || '').trim();
  if (!email || !password) throw new Error('Set STAFF_EMAIL and STAFF_PASSWORD.');
  const login = await call('POST', '/auth/v1/token?grant_type=password', { email, password });
  if (!login.ok) throw new Error('Staff login failed: ' + errText(login));
  const staff = login.json.access_token;

  // Is Phase 0 applied?
  const probe = await call('POST', '/rest/v1/rpc/rider_lookup', { p_phone: '0000000000' });
  if (!probe.ok) throw new Error('Phase 0 migration is not applied yet (rider_lookup missing).');

  // --- What an outsider with the app's public key can do -------------------
  const anonOrders = await call('GET', '/rest/v1/orders?select=id,delivery_otp&limit=5');
  check('Anon cannot read orders (addresses, OTPs)', anonOrders.ok && anonOrders.json.length === 0, `${anonOrders.json.length ?? errText(anonOrders)} rows`);
  const anonRiders = await call('GET', '/rest/v1/delivery_partners?select=id,phone&limit=5');
  check('Anon cannot read riders\' phone numbers', anonRiders.ok && anonRiders.json.length === 0);
  const anonView = await call('GET', '/rest/v1/rider_orders_view?select=id&limit=5');
  check('Anon cannot use the rider order view', !anonView.ok, errText(anonView));
  const anonHistory = await call('GET', '/rest/v1/order_status_history?select=id&limit=5');
  check('Anon cannot read order status history', anonHistory.ok && anonHistory.json.length === 0);
  const anonItems = await call('GET', '/rest/v1/order_items?select=id&limit=5');
  check('Anon cannot read order items', anonItems.ok && anonItems.json.length === 0);

  const variant = (await call('GET', '/rest/v1/product_variants?sku=eq.VAR-1-1&select=id,selling_price')).json[0];
  const items = [{ variant_id: variant.id, quantity: 1 }];
  const anonOrder = await call('POST', '/rest/v1/rpc/place_order',
    { p_order: { payment_method: 'cod', item_total: Number(variant.selling_price) }, p_items: items });
  check('Anon cannot place an order (sign-in required)', !anonOrder.ok, errText(anonOrder));
  const anonInsert = await call('POST', '/rest/v1/orders',
    { order_number: 'HACK-1', item_total: 1, grand_total: 1, payment_method: 'cod' });
  check('Anon cannot insert an order directly', !anonInsert.ok, errText(anonInsert));
  const anonStatus = await call('POST', '/rest/v1/rpc/set_rider_status', { p_rider_id: '00000000-0000-0000-0000-000000000000', p_status: 'offline' });
  check('Anon cannot change rider status', !anonStatus.ok, errText(anonStatus));

  // --- A real order, then tampering attempts ------------------------------
  const placed = await call('POST', '/rest/v1/rpc/place_order', {
    p_order: { payment_method: 'cod', item_total: Number(variant.selling_price), delivery_instructions: 'LIVE SECURITY TEST - safe to ignore' },
    p_items: items,
  }, staff);
  check('A signed-in user can place an order', placed.ok, placed.ok ? placed.json.order_number : errText(placed));
  if (!placed.ok) throw new Error('Cannot continue without a test order.');
  const id = placed.json.id;

  const anonEdit = await call('PATCH', `/rest/v1/orders?id=eq.${id}`, { grand_total: 1, order_status: 'delivered' });
  check('Anon cannot edit the order', anonEdit.ok && Array.isArray(anonEdit.json) && anonEdit.json.length === 0);
  const staffTotal = await call('PATCH', `/rest/v1/orders?id=eq.${id}`, { grand_total: 1 }, staff);
  check('Even staff cannot change the order total', !staffTotal.ok && /ORDER_FIELD_PROTECTED/.test(JSON.stringify(staffTotal.json)), errText(staffTotal));
  const staffOtp = await call('PATCH', `/rest/v1/orders?id=eq.${id}`, { delivery_otp: '0000' }, staff);
  check('Even staff cannot change the delivery OTP', !staffOtp.ok, errText(staffOtp));
  const staffPaid = await call('PATCH', `/rest/v1/orders?id=eq.${id}`, { payment_status: 'captured' }, staff);
  check('Even staff cannot mark a payment captured', !staffPaid.ok, errText(staffPaid));

  const hist = await call('GET', `/rest/v1/order_status_history?order_id=eq.${id}&select=new_status`, null, staff);
  check('The database recorded the "placed" status itself', hist.ok && hist.json.some(h => h.new_status === 'placed'));

  // Clean up: staff cancel (releases the reserved stock)
  const cancel = await call('PATCH', `/rest/v1/orders?id=eq.${id}`,
    { order_status: 'cancelled', cancelled_by: 'store', cancellation_reason: 'LIVE SECURITY TEST cleanup' }, staff);
  check('Staff can still cancel orders', cancel.ok && cancel.json.length === 1);

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exitCode = fail ? 1 : 0;
})().catch(e => { console.error('Live security check failed:', e.message); process.exitCode = 1; });
