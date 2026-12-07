// Live Phase 3 (support tickets + chat) check against YOUR Supabase project,
// after 20261205000000_support_chat.sql is applied.
//
// The staff login acts as the customer of one test order: it raises tickets,
// uploads a test photo, chats, and checks the database rules. At the end the
// test order is cancelled and the test tickets are closed.
//
// Command Prompt, from this folder:
//   set STAFF_EMAIL=manager@quickbasket.com
//   set STAFF_PASSWORD=...
//   node live_support_check.js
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
async function call(method, p, body, token, raw) {
  const headers = { apikey: ANON, Authorization: `Bearer ${token || ANON}` };
  if (raw) headers['Content-Type'] = raw.type;
  else headers['Content-Type'] = 'application/json';
  headers.Prefer = 'return=representation';
  const r = await fetch(URL + p, {
    method,
    headers,
    body: raw ? raw.bytes : body == null ? undefined : JSON.stringify(body),
  });
  const text = await r.text();
  let json; try { json = JSON.parse(text); } catch { json = text; }
  return { status: r.status, ok: r.ok, json };
}
const msg = (res) => `${res.status} ${res.json && (res.json.message || res.json.error || res.json.msg || '')}`.slice(0, 140);
const rpc = (fn, args, token) => call('POST', `/rest/v1/rpc/${fn}`, args, token);
const has = (res, code) => !res.ok && JSON.stringify(res.json).includes(code);
// 1x1 PNG
const PNG = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGMAAQAABQABDQottAAAAABJRU5ErkJggg==', 'base64');

(async () => {
  const email = (process.env.STAFF_EMAIL || '').trim(), password = (process.env.STAFF_PASSWORD || '').trim();
  if (!email || !password) throw new Error('Set STAFF_EMAIL and STAFF_PASSWORD.');
  const login = await call('POST', '/auth/v1/token?grant_type=password', { email, password });
  if (!login.ok) throw new Error('Staff login failed: ' + msg(login));
  const staff = login.json.access_token, uid = login.json.user.id;
  const probe = await rpc('my_support_tickets', {}, staff);
  if (!probe.ok) throw new Error('Phase 3 migration is not applied yet (my_support_tickets missing): ' + msg(probe));

  const variant = (await call('GET', '/rest/v1/product_variants?sku=eq.VAR-6-1&select=id,selling_price')).json[0];
  const placed = await rpc('place_order', {
    p_order: { payment_method: 'cod', item_total: Number(variant.selling_price), delivery_instructions: 'LIVE SUPPORT TEST - safe to ignore' },
    p_items: [{ variant_id: variant.id, quantity: 1 }],
  }, staff);
  if (!placed.ok) throw new Error('Could not place the test order: ' + msg(placed));
  const orderId = placed.json.id;
  const ticketIds = [];

  try {
    // Raising tickets
    const t1 = await rpc('create_support_ticket', { p_category: 'missing_item', p_message: 'LIVE TEST: bread missing', p_order_id: orderId }, staff);
    check('A customer raises a ticket on their order', t1.ok && /^T-\d+$/.test(t1.json.ticket_number), msg(t1));
    if (t1.ok) ticketIds.push(t1.json.ticket_id);
    const again = await rpc('create_support_ticket', { p_category: 'missing_item', p_message: 'LIVE TEST: still missing', p_order_id: orderId }, staff);
    check('Raising the same problem again adds to the open ticket', again.ok && again.json.reused === true && again.json.ticket_id === t1.json.ticket_id, msg(again));
    const noPhoto = await rpc('create_support_ticket', { p_category: 'damaged_item', p_message: 'broken', p_order_id: orderId }, staff);
    check('A damaged item needs a photo', has(noPhoto, 'PHOTO_REQUIRED'), msg(noPhoto));
    const noOrder = await rpc('create_support_ticket', { p_category: 'late_delivery', p_message: 'late' }, staff);
    check('Order problems need the order', has(noOrder, 'ORDER_REQUIRED'), msg(noOrder));
    const anonCreate = await rpc('create_support_ticket', { p_category: 'other', p_message: 'hi' });
    check('Anon cannot raise tickets', !anonCreate.ok, msg(anonCreate));
    const direct = await call('POST', '/rest/v1/support_messages', { ticket_id: t1.json.ticket_id, sender_role: 'staff', body: 'fake' }, staff);
    check('Nobody inserts chat messages directly', !direct.ok, msg(direct));
    const directTicket = await call('PATCH', `/rest/v1/support_tickets?id=eq.${t1.json.ticket_id}`, { status: 'closed' }, staff);
    check('Tickets are not edited directly (functions only)', !directTicket.ok || (Array.isArray(directTicket.json) && directTicket.json.length === 0), msg(directTicket));

    // Photos (private bucket)
    const photo = `${uid}/live-test-${Date.now()}.png`;
    const up = await call('POST', `/storage/v1/object/support-attachments/${photo}`, null, staff, { type: 'image/png', bytes: PNG });
    check('Uploading a photo into your own folder works', up.ok, msg(up));
    const foreign = await call('POST', `/storage/v1/object/support-attachments/00000000-0000-0000-0000-000000000000/x-${Date.now()}.png`, null, staff, { type: 'image/png', bytes: PNG });
    check('Uploading into someone else\'s folder is refused', !foreign.ok, msg(foreign));
    const notImage = await call('POST', `/storage/v1/object/support-attachments/${uid}/x-${Date.now()}.txt`, null, staff, { type: 'text/plain', bytes: Buffer.from('hello') });
    check('Only images are accepted', !notImage.ok, msg(notImage));
    const anonSign = await call('POST', `/storage/v1/object/sign/support-attachments/${photo}`, { expiresIn: 60 });
    check('Anon cannot get a link to the photo', !anonSign.ok, msg(anonSign));
    const pub = await fetch(`${URL}/storage/v1/object/public/support-attachments/${photo}`);
    check('The bucket is not public', !pub.ok, String(pub.status));
    const sign = await call('POST', `/storage/v1/object/sign/support-attachments/${photo}`, { expiresIn: 60 }, staff);
    check('The uploader gets a short-lived link', sign.ok && !!(sign.json.signedURL || sign.json.signedUrl), msg(sign));

    const t2 = await rpc('create_support_ticket', { p_category: 'damaged_item', p_message: 'LIVE TEST: eggs broken', p_order_id: orderId, p_attachment_path: photo }, staff);
    check('A damaged-item ticket with your own photo is accepted', t2.ok, msg(t2));
    if (t2.ok) ticketIds.push(t2.json.ticket_id);
    const badPhoto = await rpc('create_support_ticket', { p_category: 'damaged_item', p_message: 'x', p_order_id: orderId, p_attachment_path: '00000000-0000-0000-0000-000000000000/a.png' }, staff);
    check('Someone else\'s photo cannot be attached', has(badPhoto, 'INVALID_ATTACHMENT'), msg(badPhoto));

    // Chat
    const sent = await rpc('send_support_message', { p_ticket_id: t1.json.ticket_id, p_body: 'LIVE TEST: any update?' }, staff);
    check('Sending a chat message works and hides the sender id', sent.ok && sent.json.sender_id === undefined, msg(sent));
    const asSupport = await rpc('send_support_message', { p_ticket_id: t1.json.ticket_id, p_body: 'LIVE TEST: reply from admin', p_as_staff: true }, staff);
    check('A reply from the Admin panel counts as QuickBasket Support (even on your own ticket)',
      asSupport.ok && asSupport.json.sender_role === 'staff' && asSupport.json.sender_name === 'QuickBasket Support', msg(asSupport));
    const th = await rpc('support_ticket_thread', { p_ticket_id: t1.json.ticket_id }, staff);
    check('The conversation loads with every message', th.ok && th.json.messages.length >= 3, msg(th));
    const anonThread = await rpc('support_ticket_thread', { p_ticket_id: t1.json.ticket_id });
    check('Anon cannot read a conversation', !anonThread.ok, msg(anonThread));
    const anonRows = await call('GET', '/rest/v1/support_messages?select=id&limit=1');
    check('Anon reads no messages from the table', !anonRows.ok || anonRows.json.length === 0, msg(anonRows));
    const mine = await rpc('my_support_tickets', {}, staff);
    check('My tickets lists both test tickets', mine.ok && ticketIds.every(id => mine.json.some(t => t.id === id)), msg(mine));

    // Staff queue and lifecycle
    const q = await rpc('admin_support_queue', {}, staff);
    const row = q.ok && q.json.find(t => t.id === t1.json.ticket_id);
    check('The staff queue shows the ticket with its order and priority', !!row && row.priority === 'high' && !!row.order_number, msg(q));
    const anonQ = await rpc('admin_support_queue', {});
    check('Anon cannot open the staff queue', !anonQ.ok, msg(anonQ));
    const res = await rpc('update_support_ticket', { p_ticket_id: t1.json.ticket_id, p_status: 'resolved' }, staff);
    const last = (await rpc('support_ticket_thread', { p_ticket_id: t1.json.ticket_id }, staff)).json.messages.at(-1);
    check('Resolving posts a note in the chat', res.ok && res.json.status === 'resolved' && last.sender_role === 'system', msg(res));
    const reopen = await rpc('send_support_message', { p_ticket_id: t1.json.ticket_id, p_body: 'LIVE TEST: not fixed' }, staff);
    const st = (await rpc('support_ticket_thread', { p_ticket_id: t1.json.ticket_id }, staff)).json.ticket.status;
    check('A customer reply reopens a resolved ticket', reopen.ok && st === 'open', st);
  } finally {
    for (const id of ticketIds) await rpc('update_support_ticket', { p_ticket_id: id, p_status: 'closed' }, staff);
    if (ticketIds.length) {
      const closedSend = await rpc('send_support_message', { p_ticket_id: ticketIds[0], p_body: 'after close' }, staff);
      check('A closed ticket takes no more messages', has(closedSend, 'TICKET_CLOSED'), msg(closedSend));
    }
    const cancel = await rpc('cancel_my_order', { p_order_id: orderId, p_reason: 'LIVE SUPPORT TEST cleanup' }, staff);
    console.log(cancel.ok ? '\nCleanup: test order cancelled, test tickets closed.' : '\nCleanup: could not cancel the test order: ' + msg(cancel));
  }
  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})().catch(e => { console.error('ERROR:', e.message); process.exit(1); });
