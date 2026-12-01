// Live check against YOUR Supabase project, after the inventory migrations are applied.
//
// Proves, on the real database:
//   1. Two independent "devices" (separate sessions, nothing shared) read the
//      same stock.
//   2. 20 customers ordering the last 5 units at the same moment: exactly 5 win.
//   3. Both devices immediately see the same reserved / available numbers.
//   4. Cancelling the test orders releases the stock; the original level is restored.
//
// Run (from this folder):
//   STAFF_EMAIL=manager@quickbasket.com STAFF_PASSWORD=... node live_check.js
//
// Uses the public anon key from lib/core/config/supabase_config.dart plus the
// staff login you pass in the environment. Nothing is written to disk. Test
// orders are marked "LIVE INVENTORY TEST" and cancelled at the end.
const fs = require('fs');
const path = require('path');

const cfg = fs.readFileSync(path.resolve(__dirname, '../../../lib/core/config/supabase_config.dart'), 'utf8');
const URL = process.env.SUPABASE_URL || cfg.match(/defaultValue:\s*'(https:\/\/[^']+)'/)[1];
const ANON = process.env.SUPABASE_ANON_KEY || cfg.match(/defaultValue:\s*'(eyJ[^']+)'/)[1];
const SKU = process.env.TEST_SKU || 'VAR-7-1';
const BUYERS = 20, UNITS = 5;

const headers = (token) => ({ apikey: ANON, Authorization: `Bearer ${token || ANON}`, 'Content-Type': 'application/json' });
async function call(method, p, body, token) {
  const r = await fetch(URL + p, { method, headers: { ...headers(token), Prefer: 'return=representation' }, body: body ? JSON.stringify(body) : undefined });
  const text = await r.text();
  let json; try { json = JSON.parse(text); } catch { json = text; }
  if (!r.ok) { const e = new Error(json.message || json.error_description || json.msg || text); e.details = json.details; throw e; }
  return json;
}
// Each "device" is its own function with its own fetch calls and no shared state.
const device = (name) => ({
  name,
  read: async () => (await call('GET', `/rest/v1/product_variants?sku=eq.${SKU}&select=id,unit,selling_price,stock_quantity,reserved_quantity,products(name)`))[0],
});

(async () => {
  const email = (process.env.STAFF_EMAIL || '').trim(), password = (process.env.STAFF_PASSWORD || '').trim();
  if (!email || !password) throw new Error('Set STAFF_EMAIL and STAFF_PASSWORD (the staff account created with grant_staff_role).');
  const login = await call('POST', '/auth/v1/token?grant_type=password', { email, password });
  const staff = login.access_token;

  const A = device('Device A (browser)'), B = device('Device B (phone)');
  const before = await A.read();
  if (!before || before.reserved_quantity === undefined) throw new Error('Inventory migrations are not applied yet.');
  const original = before.stock_quantity;
  console.log(`Product: ${before.products.name} ${before.unit} (${SKU})`);
  console.log(`Start:   shelf ${before.stock_quantity}, reserved ${before.reserved_quantity}`);

  const fromB = await B.read();
  console.log(`[1] Both devices read the same stock: ${fromB.stock_quantity === before.stock_quantity && fromB.reserved_quantity === before.reserved_quantity ? 'PASS' : 'FAIL'}`);

  // Leave exactly UNITS available.
  await call('POST', '/rest/v1/rpc/adjust_stock', { p_type: 'correction', p_quantity: before.reserved_quantity + UNITS, p_variant_id: before.id, p_note: 'LIVE INVENTORY TEST setup' }, staff);

  // Orders need a signed-in user (Phase 0); the staff login places the test orders.
  const order = () => call('POST', '/rest/v1/rpc/place_order', {
    p_order: { payment_method: 'cod', item_total: Number(before.selling_price), delivery_instructions: 'LIVE INVENTORY TEST - safe to ignore' },
    p_items: [{ variant_id: before.id, quantity: 1 }],
  }, staff).then(o => ({ ok: true, id: o.id }), e => ({ ok: false, err: e.message }));
  const results = await Promise.all(Array.from({ length: BUYERS }, order));
  const won = results.filter(r => r.ok), refused = results.filter(r => !r.ok && r.err === 'INSUFFICIENT_STOCK');
  console.log(`[2] ${BUYERS} simultaneous buyers for ${UNITS} units: ${won.length} succeeded, ${refused.length} refused (INSUFFICIENT_STOCK) — ${won.length === UNITS && refused.length === BUYERS - UNITS ? 'PASS' : 'FAIL'}`);

  const [a, b] = await Promise.all([A.read(), B.read()]);
  const same = a.stock_quantity === b.stock_quantity && a.reserved_quantity === b.reserved_quantity;
  console.log(`[3] After the rush — ${A.name}: shelf ${a.stock_quantity}, reserved ${a.reserved_quantity}, available ${a.stock_quantity - a.reserved_quantity}; ${B.name}: shelf ${b.stock_quantity}, reserved ${b.reserved_quantity}, available ${b.stock_quantity - b.reserved_quantity} — ${same && a.stock_quantity - a.reserved_quantity === 0 ? 'PASS' : 'FAIL'}`);

  for (const w of won) {
    await call('PATCH', `/rest/v1/orders?id=eq.${w.id}`, { order_status: 'cancelled', cancelled_by: 'store', cancellation_reason: 'LIVE INVENTORY TEST cleanup' }, staff);
  }
  const released = await B.read();
  console.log(`[4] Test orders cancelled; reservations released: ${released.reserved_quantity === before.reserved_quantity ? 'PASS' : 'FAIL'}`);

  if (released.stock_quantity !== original) {
    await call('POST', '/rest/v1/rpc/adjust_stock', { p_type: 'correction', p_quantity: original, p_variant_id: before.id, p_note: 'LIVE INVENTORY TEST restore' }, staff);
  }
  const end = await A.read();
  console.log(`End:     shelf ${end.stock_quantity}, reserved ${end.reserved_quantity} (original shelf ${original}) — ${end.stock_quantity === original ? 'restored' : 'NOT restored'}`);
})().catch(e => { console.error('Live check failed:', e.message); process.exitCode = 1; });
