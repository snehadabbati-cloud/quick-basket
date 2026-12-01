// Live Phase 1 (ratings & reviews) check against YOUR Supabase project, after
// 20261202000000_ratings_reviews.sql is applied.
//
// The staff login acts as the customer of one test order: it places the order,
// marks it delivered, rates it, and checks the database rules and the rating
// recalculation. At the end the test reviews are HIDDEN (so they never count
// toward real ratings) and the test tickets are closed.
//
// Command Prompt, from this folder:
//   set STAFF_EMAIL=manager@quickbasket.com
//   set STAFF_PASSWORD=...
//   node live_reviews_check.js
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
async function call(method, p, body, token) {
  const r = await fetch(URL + p, {
    method,
    headers: { apikey: ANON, Authorization: `Bearer ${token || ANON}`, 'Content-Type': 'application/json', Prefer: 'return=representation' },
    body: body ? JSON.stringify(body) : undefined,
  });
  const text = await r.text();
  let json; try { json = JSON.parse(text); } catch { json = text; }
  return { status: r.status, ok: r.ok, json };
}
const msg = (res) => `${res.status} ${res.json && (res.json.message || res.json.error_description || res.json.msg || '')}`;

(async () => {
  const email = (process.env.STAFF_EMAIL || '').trim(), password = (process.env.STAFF_PASSWORD || '').trim();
  if (!email || !password) throw new Error('Set STAFF_EMAIL and STAFF_PASSWORD.');
  const login = await call('POST', '/auth/v1/token?grant_type=password', { email, password });
  if (!login.ok) throw new Error('Staff login failed: ' + msg(login));
  const staff = login.json.access_token;
  if (!(await call('GET', '/rest/v1/public_product_reviews?select=id&limit=1')).ok) {
    throw new Error('Phase 1 migration is not applied yet (public_product_reviews missing).');
  }

  const variant = (await call('GET', '/rest/v1/product_variants?sku=eq.VAR-6-1&select=id,product_id,selling_price')).json[0];
  const productBefore = (await call('GET', `/rest/v1/products?id=eq.${variant.product_id}&select=rating,review_count`)).json[0];
  const rider = (await call('GET', '/rest/v1/delivery_partners?select=id,name&limit=1', null, staff)).json[0];

  const placed = await call('POST', '/rest/v1/rpc/place_order', {
    p_order: { payment_method: 'cod', item_total: Number(variant.selling_price), delivery_instructions: 'LIVE REVIEWS TEST - safe to ignore' },
    p_items: [{ variant_id: variant.id, quantity: 1 }],
  }, staff);
  if (!placed.ok) throw new Error('Could not place the test order: ' + msg(placed));
  const id = placed.json.id;

  const early = await call('POST', '/rest/v1/rpc/submit_order_review', { p_order_id: id, p_products: [{ variant_id: variant.id, rating: 5 }] }, staff);
  check('An order cannot be rated before delivery', !early.ok && /REVIEW_NOT_ALLOWED/.test(JSON.stringify(early.json)), msg(early));

  const deliver = await call('PATCH', `/rest/v1/orders?id=eq.${id}`, {
    ...(rider ? { rider_id: rider.id, rider_name: rider.name } : {}),
    order_status: 'delivered', delivery_stage: 'delivered', picked_up_at: new Date().toISOString(), delivered_at: new Date().toISOString(),
  }, staff);
  check('Test order marked delivered', deliver.ok && deliver.json.length === 1, msg(deliver));

  const anonRate = await call('POST', '/rest/v1/rpc/submit_order_review', { p_order_id: id, p_rider: { rating: 1 } });
  check('Anon cannot rate an order', !anonRate.ok, msg(anonRate));
  if (rider) {
    const badTag = await call('POST', '/rest/v1/rpc/submit_order_review', { p_order_id: id, p_rider: { rating: 5, tags: ['bribed_me'] } }, staff);
    check('Unknown feedback tags are refused', !badTag.ok && /INVALID_TAG/.test(JSON.stringify(badTag.json)), msg(badTag));
  } else {
    console.log('SKIP  Rider rating checks — no delivery partner in the database (run supabase/seed_test_riders.sql to include them)');
  }

  const submitted = await call('POST', '/rest/v1/rpc/submit_order_review', {
    p_order_id: id,
    p_rider: rider ? { rating: 2, tags: ['late'], comment: 'LIVE TEST' } : null,
    p_products: [{ variant_id: variant.id, rating: 2, comment: 'LIVE TEST review' }],
  }, staff);
  check('The order owner submits ratings after delivery', submitted.ok && submitted.json.products.length === 1, msg(submitted));
  if (rider) {
    const riderRow = (await call('GET', `/rest/v1/delivery_partners?id=eq.${rider.id}&select=rating,rating_count`, null, staff)).json[0];
    check('The rider rating is recalculated by the database', riderRow.rating_count >= 1, JSON.stringify(riderRow));
  }

  const productAfter = (await call('GET', `/rest/v1/products?id=eq.${variant.product_id}&select=rating,review_count`)).json[0];
  check('The product rating is recalculated by the database',
        productAfter.review_count === (productBefore.review_count || 0) + 1, `${JSON.stringify(productBefore)} -> ${JSON.stringify(productAfter)}`);
  const tickets = (await call('GET', `/rest/v1/support_tickets?order_id=eq.${id}&select=id,ticket_number,category,is_internal`, null, staff)).json;
  check('A 2-star review opens an internal support ticket', tickets.length >= 1 && tickets.every(t => t.category === 'low_rating' && t.is_internal),
        tickets.map(t => t.ticket_number).join(', '));
  check('Anon cannot read support tickets', (await call('GET', '/rest/v1/support_tickets?select=id&limit=5')).json.length === 0);
  const pub = (await call('GET', `/rest/v1/public_product_reviews?product_id=eq.${variant.product_id}&select=*&order=created_at.desc&limit=1`)).json;
  check('Shoppers see the review as a verified purchase, without customer identity',
        pub.length === 1 && pub[0].verified_purchase === true && !('customer_id' in pub[0]));
  const anonAdmin = await call('GET', '/rest/v1/admin_reviews?select=id&limit=1');
  check('Anon cannot use the admin review list', !anonAdmin.ok, msg(anonAdmin));
  const direct = await call('POST', '/rest/v1/product_reviews', { order_id: id, rating: 5 }, staff);
  check('Nobody can write reviews directly (functions only)', !direct.ok, msg(direct));

  // Clean up: hide the test reviews (they stop counting) and close the tickets.
  const mine = (await call('GET', `/rest/v1/admin_reviews?order_id=eq.${id}&select=kind,id`, null, staff)).json;
  for (const r of mine) {
    await call('POST', '/rest/v1/rpc/set_review_hidden', { p_kind: r.kind, p_review_id: r.id, p_hidden: true, p_reason: 'Live test review' }, staff);
  }
  const productClean = (await call('GET', `/rest/v1/products?id=eq.${variant.product_id}&select=rating,review_count`)).json[0];
  check('Hiding the test reviews restores the real rating', productClean.review_count === (productBefore.review_count || 0),
        JSON.stringify(productClean));
  for (const t of tickets) {
    await call('PATCH', `/rest/v1/support_tickets?id=eq.${t.id}`, { status: 'closed', resolved_at: new Date().toISOString() }, staff);
  }

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exitCode = fail ? 1 : 0;
})().catch(e => { console.error('Live reviews check failed:', e.message); process.exitCode = 1; });
