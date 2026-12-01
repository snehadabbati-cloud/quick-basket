// Inventory test harness: real Postgres 17, all project migrations, real concurrency.
const path = require('path');
const fs = require('fs');
const EmbeddedPostgres = require('embedded-postgres').default;
const { Client, Pool } = require('pg');

// Usage (from this folder): npm install && npm test
const PROJECT = process.argv[2] || path.resolve(__dirname, '..', '..', '..');
const MIG_DIR = path.join(PROJECT, 'supabase', 'migrations');
const DATA = path.join(require('os').tmpdir(), 'qb-inventory-test-pg');
const PORT = 54329;

let passed = 0, failed = 0;
const results = [];
function ok(name, cond, extra = '') {
  if (cond) { passed++; results.push(`  PASS  ${name}${extra ? '  — ' + extra : ''}`); }
  else { failed++; results.push(`  FAIL  ${name}${extra ? '  — ' + extra : ''}`); }
}
async function expectError(name, fn, code) {
  try { await fn(); ok(name, false, 'no error raised'); }
  catch (e) { ok(name, String(e.message).includes(code), `${e.message}`.slice(0, 110)); }
}

(async () => {
  fs.rmSync(DATA, { recursive: true, force: true });
  const pgServer = new EmbeddedPostgres({ databaseDir: DATA, user: 'postgres', password: 'postgres', port: PORT, persistent: false, initdbFlags: ['--encoding=UTF8', '--locale=C'], onLog: () => {}, onError: () => {} });
  await pgServer.initialise();
  await pgServer.start();
  await pgServer.createDatabase('qb');
  const conn = { host: 'localhost', port: PORT, user: 'postgres', password: 'postgres', database: 'qb' };
  const db = new Client(conn); await db.connect();
  const pool = new Pool({ ...conn, max: 60 });
  db.on('notice', () => {});

  try {
    // ------------------------------------------------------------ setup
    await db.query(fs.readFileSync(path.join(__dirname, 'supabase_shim.sql'), 'utf8'));
    const files = fs.readdirSync(MIG_DIR).filter(f => f.endsWith('.sql')).sort();
    console.log('Applying migrations:');
    for (const f of files) {
      try { await db.query(fs.readFileSync(path.join(MIG_DIR, f), 'utf8')); console.log('  ok   ', f); }
      catch (e) { console.log('  FAIL ', f, '→', e.message); throw e; }
      if (f.startsWith('20261105')) {
        await db.query(fs.readFileSync(path.join(PROJECT, 'supabase', 'seed.sql'), 'utf8'));
        console.log('  ok    seed.sql');
      }
    }
    // Idempotency: the two new migrations must survive a second run.
    for (const f of files.filter(f => f >= '20261127')) {
      await db.query(fs.readFileSync(path.join(MIG_DIR, f), 'utf8'));
    }
    ok('New migrations are re-runnable (applied twice without error)', true);

    // users
    const mkUser = async (email, phone) => (await db.query(
      `INSERT INTO auth.users (email, phone) VALUES ($1, $2) RETURNING id`, [email, phone])).rows[0].id;
    const staff = await mkUser('manager@quickbasket.com', null);
    const staff2 = await mkUser('inventory@quickbasket.com', null); // 2nd phone-less user (old '' clash)
    ok('Two phone-less Auth users can be created (profile phone clash fixed)', !!staff && !!staff2);
    const grant = await db.query(`SELECT public.grant_staff_role('manager@quickbasket.com', 'store_manager', 'Store Manager') AS r`);
    ok('grant_staff_role() makes the manager staff', /store_manager/.test(grant.rows[0].r));
    const customers = [];
    for (let i = 0; i < 40; i++) customers.push(await mkUser(null, `+9190000${String(i).padStart(5, '0')}`));

    // session helper: act as anon / a signed-in user, exactly like PostgREST does
    async function as(uid, sql, params = []) {
      const c = await pool.connect();
      try {
        await c.query('BEGIN');
        await c.query(`SET LOCAL ROLE ${uid ? 'authenticated' : 'anon'}`);
        await c.query(`SELECT set_config('request.jwt.claim.sub', $1, true)`, [uid || '']);
        const r = await c.query(sql, params);
        await c.query('COMMIT');
        return r;
      } catch (e) { await c.query('ROLLBACK').catch(() => {}); throw e; }
      finally { c.release(); }
    }
    const V = async (sku) => (await db.query(
      `SELECT pv.*, p.name, p.inventory_mode, p.shared_stock, p.shared_reserved FROM product_variants pv
       JOIN products p ON p.id = pv.product_id WHERE pv.sku = $1`, [sku])).rows[0];
    const P = async (sku) => (await db.query(
      `SELECT p.* FROM products p JOIN product_variants pv ON pv.product_id = p.id WHERE pv.sku = $1`, [sku])).rows[0];
    const order = (uid, items, extra = {}) => as(uid,
      `SELECT public.place_order($1::jsonb, $2::jsonb) AS o`,
      [JSON.stringify({ payment_method: 'cod', ...extra }), JSON.stringify(items)]).then(r => r.rows[0].o);
    const items = async (orderId) => (await db.query(`SELECT * FROM order_items WHERE order_id = $1 ORDER BY variant_id`, [orderId])).rows;
    const setStatus = (uid, id, sets) => as(uid, `UPDATE orders SET ${sets} WHERE id = $1`, [id]);
    const adjust = (uid, args) => as(uid,
      `SELECT public.adjust_stock(p_type => $1, p_quantity => $2, p_variant_id => $3, p_product_id => $4, p_note => $5, p_order_item_id => $6) AS r`,
      [args.type, args.qty, args.variant || null, args.product || null, args.note || null, args.item || null]).then(r => r.rows[0].r);

    // ------------------------------------------------------------ catalog
    console.log('\n1. Catalog migration');
    const cnt = (await db.query(`SELECT (SELECT count(*) FROM products)::int p, (SELECT count(*) FROM product_variants)::int v,
       (SELECT count(*) FROM products WHERE brand_id IS NULL)::int nobrand,
       (SELECT count(*) FROM products p JOIN categories c ON c.id = p.category_id)::int withcat`)).rows[0];
    ok('23 products and 36 variants migrated', cnt.p === 23 && cnt.v === 36, `products=${cnt.p}, variants=${cnt.v}`);
    ok('Every product linked to a Supabase category and brand', cnt.withcat === 23 && cnt.nobrand === 0);
    const onion = await P('VAR-9-2');
    ok('Fresh Red Onions is a shared pool of 140 kg', onion.inventory_mode === 'shared' && onion.shared_stock === 140000 && onion.stock_base_unit === 'g',
       `${onion.shared_stock} ${onion.stock_base_unit}`);
    const milk1 = await V('VAR-1-1'), milk2 = await V('VAR-1-2');
    ok('Milk 500 ml and 1 L keep separate stock', milk1.inventory_mode === 'variant' && milk1.stock_quantity === 45 && milk2.stock_quantity === 30);
    ok('Pack sizes stored in base units (2 kg = 2000 g, 1 L = 1000 ml, 6 cans = 6 pc)',
       (await V('VAR-9-2')).pack_size === 2000 && milk2.pack_size === 1000 && (await V('VAR-14-2')).pack_size === 6 && (await V('VAR-14-2')).base_unit === 'pc');
    const opening = (await db.query(`SELECT count(*)::int n FROM inventory_movements WHERE movement_type = 'opening_balance'`)).rows[0].n;
    ok('Opening balances recorded in stock history', opening >= 30, `${opening} rows`);
    const anonRead = await as(null, `SELECT count(*)::int n FROM product_variants`);
    ok('Customers (anon) can still read the catalog', anonRead.rows[0].n === 36);

    // ------------------------------------------------------------ security
    console.log('\n2. Security: stock cannot be changed outside the functions');
    const before = (await V('VAR-1-1')).stock_quantity;
    const anonUpd = await as(null, `UPDATE product_variants SET stock_quantity = 999 WHERE sku = 'VAR-1-1'`);
    const custUpd = await as(customers[0], `UPDATE product_variants SET stock_quantity = 999 WHERE sku = 'VAR-1-1'`);
    ok('Anon / customer direct UPDATE of stock changes nothing', anonUpd.rowCount === 0 && custUpd.rowCount === 0 && (await V('VAR-1-1')).stock_quantity === before);
    await expectError('Even staff cannot UPDATE stock_quantity directly', async () =>
      as(staff, `UPDATE product_variants SET stock_quantity = 999 WHERE sku = 'VAR-1-1'`), 'STOCK_WRITE_FORBIDDEN');
    await expectError('Even staff cannot UPDATE reserved_quantity directly', async () =>
      as(staff, `UPDATE product_variants SET reserved_quantity = reserved_quantity + 1 WHERE sku = 'VAR-1-1'`), 'STOCK_WRITE_FORBIDDEN');
    await expectError('Even staff cannot UPDATE a shared pool directly', async () =>
      as(staff, `UPDATE products SET shared_stock = 1 WHERE id = $1`, [onion.id]), 'STOCK_WRITE_FORBIDDEN');
    const reorderUpd = await as(staff, `UPDATE product_variants SET reorder_level = 20, selling_price = selling_price WHERE sku = 'VAR-1-1'`);
    ok('Staff can still edit non-stock fields (reorder level, price)', reorderUpd.rowCount === 1);
    await expectError('Customer cannot call adjust_stock', () => adjust(customers[0], { type: 'received', qty: 5, variant: milk1.id }), 'NOT_AUTHORISED');
    await expectError('Anon cannot call adjust_stock', () => adjust(null, { type: 'received', qty: 5, variant: milk1.id }), 'permission denied');
    await expectError('Customer cannot grant themselves super_admin', async () =>
      as(customers[0], `INSERT INTO user_roles (user_id, role) VALUES ($1, 'super_admin')`, [customers[0]]), 'row-level security');
    await expectError('Customer cannot call grant_staff_role', async () =>
      as(customers[0], `SELECT grant_staff_role('x@y.z', 'super_admin')`), 'permission denied');
    await expectError('Customers cannot read stock history', async () => {
      const r = await as(customers[0], `SELECT count(*)::int n FROM inventory_movements`);
      if (r.rows[0].n === 0) throw new Error('row-level security hid all rows'); }, 'row-level security');

    // ------------------------------------------------------------ reservation
    console.log('\n3. Placing an order reserves stock (shelf unchanged)');
    const o1 = await order(customers[1], [{ variant_id: (await V('VAR-9-1')).id, quantity: 1 }], { item_total: 34 });
    let on = await P('VAR-9-1');
    ok('Order for 1 kg onions: shelf 140 kg, reserved 1 kg, available 139 kg',
       on.shared_stock === 140000 && on.shared_reserved === 1000, `shelf=${on.shared_stock}g reserved=${on.shared_reserved}g`);
    const it1 = await items(o1.id);
    ok('Order line stored with DB price and status "reserved"', it1.length === 1 && it1[0].stock_status === 'reserved' && Number(it1[0].unit_price) === 34);
    ok('Order is tied to the signed-in customer', o1.user_id === customers[1]);
    const mv1 = (await db.query(`SELECT * FROM inventory_movements WHERE order_id = $1`, [o1.id])).rows;
    ok('Reservation written to stock history with order, qty, unit, actor',
       mv1.length === 1 && mv1[0].movement_type === 'reserved' && mv1[0].base_quantity === 1000 && mv1[0].unit === 'g' && mv1[0].actor_label === 'Customer' && mv1[0].updated_by === customers[1]);

    const o2 = await order(customers[2], [{ variant_id: (await V('VAR-9-2')).id, quantity: 2 }], { item_total: 130 });
    on = await P('VAR-9-2');
    ok('Two 2 kg packs take 4 kg from the same onion pool', on.shared_reserved === 5000, `reserved=${on.shared_reserved}g`);

    const ordersBefore = (await db.query(`SELECT count(*)::int n FROM orders`)).rows[0].n;
    await expectError('Ordering more than available is refused', async () =>
      order(customers[3], [{ variant_id: (await V('VAR-7-1')).id, quantity: 3 }], { item_total: 147 }), 'INSUFFICIENT_STOCK');
    await expectError('Out-of-stock item (spinach) is refused', async () =>
      order(customers[3], [{ variant_id: (await V('VAR-4-1')).id, quantity: 1 }], { item_total: 28 }), 'INSUFFICIENT_STOCK');
    await expectError('A tampered price is refused', async () =>
      order(customers[3], [{ variant_id: milk1.id, quantity: 1 }], { item_total: 1 }), 'PRICE_CHANGED');
    ok('Refused orders leave no order behind', (await db.query(`SELECT count(*)::int n FROM orders`)).rows[0].n === ordersBefore);
    const legacy = await order(customers[3], [{ variant_id: 'var-14-1', quantity: 1 }], { item_total: 38 });
    ok('Old app ids (var-14-1) resolve through the SKU', (await items(legacy.id))[0].variant_id === (await V('VAR-14-1')).id);

    // ------------------------------------------------------------ concurrency
    console.log('\n4. Concurrency: many customers at the same moment');
    async function stampede(n, itemsFor, totalFor) {
      // Every client opens its transaction first, then all fire together.
      let release; const gate = new Promise(r => (release = r));
      const runs = Array.from({ length: n }, (_, i) => (async () => {
        const c = await pool.connect();
        try {
          await c.query('BEGIN');
          await c.query('SET LOCAL ROLE authenticated');
          await c.query(`SELECT set_config('request.jwt.claim.sub', $1, true)`, [customers[i % customers.length]]);
          await gate;
          const r = await c.query(`SELECT public.place_order($1::jsonb, $2::jsonb) AS o`,
            [JSON.stringify({ payment_method: 'cod', item_total: totalFor(i) }), JSON.stringify(itemsFor(i))]);
          await c.query('COMMIT');
          return { ok: true, o: r.rows[0].o };
        } catch (e) { await c.query('ROLLBACK').catch(() => {}); return { ok: false, err: e.message }; }
        finally { c.release(); }
      })());
      await new Promise(r => setTimeout(r, 300));
      release();
      return Promise.all(runs);
    }

    // a) last 5 bottles, 25 buyers
    const coco = await V('VAR-7-1');
    await adjust(staff, { type: 'received', qty: 3, variant: coco.id, note: 'Test restock' }); // 2 -> 5
    const r1 = await stampede(25, () => [{ variant_id: coco.id, quantity: 1 }], () => 49);
    const won1 = r1.filter(x => x.ok).length, lost1 = r1.filter(x => !x.ok && x.err === 'INSUFFICIENT_STOCK').length;
    const coco2 = await V('VAR-7-1');
    ok('25 customers race for 5 coconut waters: exactly 5 orders succeed', won1 === 5 && lost1 === 20, `succeeded=${won1}, refused=${lost1}, other=${25 - won1 - lost1}`);
    ok('…shelf 5, reserved 5, available 0 — never negative', coco2.stock_quantity === 5 && coco2.reserved_quantity === 5);

    // b) shared pool: 10 kg of onions, 30 buyers of 1 kg / 2 kg packs
    const onionPool = await P('VAR-9-1');
    await adjust(staff, { type: 'correction', qty: 10000 + onionPool.shared_reserved, product: onionPool.id, note: 'Recount for test' });
    const v91 = await V('VAR-9-1'), v92 = await V('VAR-9-2');
    const r2 = await stampede(30, i => [{ variant_id: i % 2 ? v92.id : v91.id, quantity: 1 }], i => (i % 2 ? 65 : 34));
    const wonKg = r2.filter(x => x.ok).reduce((t, x, i) => t, 0);
    const pool2 = await P('VAR-9-1');
    const reservedNew = pool2.shared_reserved - onionPool.shared_reserved;
    const okOrders = r2.filter(x => x.ok).length;
    ok('30 customers race for 10 kg of onions (mixed 1 kg / 2 kg): pool never oversold',
       reservedNew <= 10000 && pool2.shared_reserved <= pool2.shared_stock,
       `${okOrders} orders took ${reservedNew / 1000} kg of 10 kg; refused=${r2.filter(x => !x.ok).length}`);
    ok('…and the pool is used up (no stock left unsold while orders were refused)', 10000 - reservedNew < 2000,
       `${(10000 - reservedNew) / 1000} kg left`);

    // c) multi-item orders in opposite order: no deadlock
    const a = await V('VAR-17-1'), b = await V('VAR-18-1');
    const r3 = await stampede(30, i => (i % 2 ? [{ variant_id: a.id, quantity: 1 }, { variant_id: b.id, quantity: 1 }]
                                               : [{ variant_id: b.id, quantity: 1 }, { variant_id: a.id, quantity: 1 }]),
                              () => Number(a.selling_price) + Number(b.selling_price));
    const deadlocks = r3.filter(x => !x.ok && /deadlock/i.test(x.err)).length;
    ok('30 two-item orders in opposite item order: no deadlocks, all succeed', deadlocks === 0 && r3.every(x => x.ok),
       `ok=${r3.filter(x => x.ok).length}, deadlocks=${deadlocks}`);

    // ------------------------------------------------------------ lifecycle
    console.log('\n5. Order lifecycle');
    const milkV = await V('VAR-1-2');
    const o3 = await order(customers[5], [{ variant_id: milkV.id, quantity: 3 }], { item_total: 162 });
    let m = await V('VAR-1-2');
    ok('Placed: milk 1 L shelf 30, reserved 3', m.stock_quantity === 30 && m.reserved_quantity === 3);
    // Rider pickup, exactly as the Rider app writes it
    await setStatus(staff, o3.id, `delivery_stage = 'picked_up', picked_up_at = NOW(), order_status = 'out_for_delivery'`);
    m = await V('VAR-1-2');
    ok('Rider pickup: shelf 27, reserved 0', m.stock_quantity === 27 && m.reserved_quantity === 0);
    await setStatus(staff, o3.id, `order_status = 'delivered', delivered_at = NOW()`);
    m = await V('VAR-1-2');
    ok('Delivered afterwards: no second deduction', m.stock_quantity === 27 && m.reserved_quantity === 0);

    const o4 = await order(customers[6], [{ variant_id: milkV.id, quantity: 2 }], { item_total: 108 });
    await as(customers[6], `SELECT public.cancel_my_order($1, 'Changed my mind')`, [o4.id]);
    m = await V('VAR-1-2');
    ok('Cancelled before pickup: reservation released', m.stock_quantity === 27 && m.reserved_quantity === 0);
    await setStatus(staff, o4.id, `cancellation_reason = 'again'`);
    await setStatus(staff, o4.id, `order_status = 'cancelled'`);
    ok('Cancelling twice changes nothing', (await V('VAR-1-2')).reserved_quantity === 0 && (await V('VAR-1-2')).stock_quantity === 27);
    await setStatus(staff, o4.id, `order_status = 'placed'`);
    m = await V('VAR-1-2');
    ok('Undo cancel: stock reserved again', m.reserved_quantity === 2);
    await setStatus(staff, o4.id, `order_status = 'cancelled'`);

    // undo refused when stock is gone
    const butter = await V('VAR-10-2');
    const o5 = await order(customers[7], [{ variant_id: butter.id, quantity: 30 }], { item_total: 30 * 260 });
    await setStatus(staff, o5.id, `order_status = 'cancelled'`);
    const o6 = await order(customers[8], [{ variant_id: butter.id, quantity: 29 }], { item_total: 29 * 260 });
    await expectError('Undo cancel is refused when the stock was sold meanwhile', async () =>
      setStatus(staff, o5.id, `order_status = 'placed'`), 'INSUFFICIENT_STOCK');
    ok('…and the order stays cancelled', (await db.query(`SELECT order_status FROM orders WHERE id = $1`, [o5.id])).rows[0].order_status === 'cancelled');

    // cancel after pickup -> no automatic restock
    const eggs = await V('VAR-2-2');
    const o7 = await order(customers[9], [{ variant_id: eggs.id, quantity: 2 }], { item_total: 238 });
    await setStatus(staff, o7.id, `delivery_stage = 'picked_up', picked_up_at = NOW(), order_status = 'out_for_delivery'`);
    await setStatus(staff, o7.id, `order_status = 'cancelled'`);
    let e = await V('VAR-2-2');
    ok('Cancelled after pickup: NOT restocked automatically', e.stock_quantity === 16 && e.reserved_quantity === 0);
    const awaiting = (await db.query(`SELECT count(*)::int n FROM inventory_movements WHERE order_id = $1 AND movement_type = 'awaiting_return'`, [o7.id])).rows[0].n;
    ok('…logged as "awaiting return" in stock history', awaiting === 1);
    const line = (await items(o7.id))[0];
    await adjust(staff, { type: 'returned', qty: 2, item: line.id, note: 'Inspected, sealed' });
    e = await V('VAR-2-2');
    ok('Staff confirms the return after inspection: back to 18 trays', e.stock_quantity === 18);
    await expectError('The same items cannot be returned twice', async () =>
      adjust(staff, { type: 'returned', qty: 1, item: line.id }), 'NOT_RETURNABLE');

    // shared pool return converts packs -> grams
    await adjust(staff, { type: 'received', qty: 5000, product: (await P('VAR-9-2')).id, note: 'Onion delivery' });
    const o8 = await order(customers[10], [{ variant_id: v92.id, quantity: 1 }], { item_total: 65 });
    await setStatus(staff, o8.id, `picked_up_at = NOW(), order_status = 'out_for_delivery'`);
    const poolAfterPickup = (await P('VAR-9-2')).shared_stock;
    await setStatus(staff, o8.id, `order_status = 'cancelled'`);
    await adjust(staff, { type: 'returned', qty: 1, item: (await items(o8.id))[0].id });
    ok('Returned 2 kg onion pack goes back into the pool as 2000 g', (await P('VAR-9-2')).shared_stock === poolAfterPickup + 2000);

    // payment failure
    const tea = await V('VAR-16-1');
    const o9 = await order(customers[11], [{ variant_id: tea.id, quantity: 2 }], { item_total: 558, payment_method: 'upi', payment_status: 'pending' });
    ok('Online order holds 2 packs of tea', (await V('VAR-16-1')).reserved_quantity === 2);
    // Payment status comes from the payment server (service role), not a client.
    await db.query(`UPDATE orders SET payment_status = 'failed' WHERE id = $1`, [o9.id]);
    ok('Payment failed: reservation released', (await V('VAR-16-1')).reserved_quantity === 0);
    await setStatus(staff, o9.id, `order_status = 'cancelled'`);
    ok('Cancelling the failed order afterwards releases nothing twice', (await V('VAR-16-1')).reserved_quantity === 0 && (await V('VAR-16-1')).stock_quantity === 45);

    // ------------------------------------------------------------ adjustments
    console.log('\n6. Admin adjustments');
    const atta = await V('VAR-5-1');
    const oA = await order(customers[12], [{ variant_id: atta.id, quantity: 4 }], { item_total: 4 * 235 });
    let r = await adjust(staff, { type: 'received', qty: 10, variant: atta.id, note: 'Invoice 2231' });
    ok('Received +10 bags: shelf 50, reserved 4, available 46', r.on_shelf === 50 && r.reserved === 4 && r.available === 46);
    r = await adjust(staff, { type: 'damaged', qty: 3, variant: atta.id, note: 'Torn bags' });
    ok('Damaged −3: shelf 47', r.on_shelf === 47);
    await expectError('Cannot remove stock that is reserved for orders', async () =>
      adjust(staff, { type: 'correction', qty: 2, variant: atta.id }), 'BELOW_RESERVED');
    r = await adjust(staff, { type: 'correction', qty: 44, variant: atta.id, note: 'Cycle count' });
    ok('Count correction to 44', r.on_shelf === 44 && r.available === 40);
    const hist = (await db.query(`SELECT movement_type, quantity, unit, base_quantity, base_unit, previous_quantity, new_quantity,
        note, actor_label, updated_by FROM inventory_movements WHERE variant_id = $1 ORDER BY created_at, id`, [atta.id])).rows;
    const adj = hist.filter(h => ['received', 'damaged', 'correction'].includes(h.movement_type));
    ok('Each adjustment in history with qty, unit, kg, before/after, note and staff user',
       adj.length === 3 && adj[0].base_quantity === 50000 && adj[0].base_unit === 'g' && adj[0].previous_quantity === 40 && adj[0].new_quantity === 50
       && adj.every(h => h.updated_by === staff && h.actor_label === 'Store Manager') && adj[0].note === 'Invoice 2231',
       adj.map(h => `${h.movement_type} ${h.quantity} ${h.unit} (${h.base_quantity} ${h.base_unit}) ${h.previous_quantity}→${h.new_quantity}`).join('; '));

    // ------------------------------------------------------------ global invariants
    // ------------------------------------------------------------ Phase 0: order security
    console.log('\n8. Phase 0: order security');
    {
    const custA = customers[20], custB = customers[21];
    const riderUserA = await mkUser(null, '+919876543210');   // Ramesh: signs in with his registered number
    const riderUserB = await mkUser(null, '+919876543211');   // Suresh
    const strangerSamePhone = await mkUser(null, '+91-98765-43210'); // same digits, different login
    const notARider = await mkUser(null, '+919999999999');
    // Staff register the partners (as the Admin Panel does).
    const addRider = (name, phone) => as(staff,
      `INSERT INTO delivery_partners (name, phone, vehicle_number) VALUES ($1, $2, 'TS 08 AB 1234') RETURNING id`, [name, phone])
      .then(r => r.rows[0].id);
    const riderA = await addRider('Ramesh Kumar', '+91 98765 43210');
    const riderB = await addRider('Suresh Reddy', '+91 98765 43211');
    const milkS = await V('VAR-1-1');
    const placeA = () => order(custA, [{ variant_id: milkS.id, quantity: 1 }], { item_total: Number(milkS.selling_price) });
    const ordA = await placeA();
    const assign = (orderId, riderId, name) => as(staff,
      `UPDATE orders SET rider_id = $2, rider_name = $3, order_status = 'partner_assigned', delivery_stage = 'assigned', assigned_at = NOW() WHERE id = $1`,
      [orderId, riderId, name]);

    // Reading orders
    ok('Anon cannot read any order', (await as(null, `SELECT count(*)::int n FROM orders`)).rows[0].n === 0);
    const seenByA = (await as(custA, `SELECT user_id FROM orders`)).rows;
    ok('A customer reads only their own orders', seenByA.length >= 1 && seenByA.every(r => r.user_id === custA), `${seenByA.length} visible`);
    ok('Another customer cannot read that order',
       (await as(custB, `SELECT count(*)::int n FROM orders WHERE id = $1`, [ordA.id])).rows[0].n === 0);
    ok('Staff read every order', (await as(staff, `SELECT count(*)::int n FROM orders`)).rows[0].n ===
       (await db.query(`SELECT count(*)::int n FROM orders`)).rows[0].n);
    await expectError('Anon cannot use the rider order view', async () => as(null, `SELECT * FROM rider_orders_view`), 'permission denied');
    ok('A customer sees nothing in the rider order view', (await as(custA, `SELECT count(*)::int n FROM rider_orders_view`)).rows[0].n === 0);

    // Placing and changing orders
    await expectError('Placing an order requires sign-in', async () =>
      order(null, [{ variant_id: milkS.id, quantity: 1 }], { item_total: Number(milkS.selling_price) }), 'permission denied');
    const spoof = await order(custA, [{ variant_id: milkS.id, quantity: 1 }], { item_total: Number(milkS.selling_price), user_id: custB });
    ok('The order owner is the signed-in user, never a client-supplied id', spoof.user_id === custA);
    await expectError('Customers cannot insert orders directly', async () =>
      as(custA, `INSERT INTO orders (order_number, user_id, store_id, item_total, grand_total, payment_method)
                 SELECT 'HACK-1', $1, id, 1, 1, 'cod' FROM stores LIMIT 1`, [custA]), 'row-level security');
    const ownEdit = await as(custA, `UPDATE orders SET grand_total = 1, order_status = 'delivered' WHERE id = $1`, [ordA.id]);
    ok('A customer cannot edit their order directly (total, status)', ownEdit.rowCount === 0);
    await expectError('Staff cannot change an order total', async () =>
      as(staff, `UPDATE orders SET grand_total = 1 WHERE id = $1`, [ordA.id]), 'ORDER_FIELD_PROTECTED');
    await expectError('Staff cannot change the delivery OTP', async () =>
      as(staff, `UPDATE orders SET delivery_otp = '0000' WHERE id = $1`, [ordA.id]), 'ORDER_FIELD_PROTECTED');
    await expectError('Staff cannot mark a payment captured', async () =>
      as(staff, `UPDATE orders SET payment_status = 'captured' WHERE id = $1`, [ordA.id]), 'ORDER_FIELD_PROTECTED');
    await expectError('Customers cannot write status history directly', async () =>
      as(custA, `INSERT INTO order_status_history (order_id, new_status) VALUES ($1, 'delivered')`, [ordA.id]), 'row-level security');

    // Customer cancellation
    await expectError('A customer cannot cancel someone else\'s order', async () =>
      as(custB, `SELECT cancel_my_order($1)`, [ordA.id]), 'NOT_YOUR_ORDER');
    const cancelMe = await placeA();
    const shelfBefore = (await V('VAR-1-1')).reserved_quantity;
    const cancelled = (await as(custA, `SELECT cancel_my_order($1, 'Ordered by mistake') AS o`, [cancelMe.id])).rows[0].o;
    ok('A customer cancels their own order within 60 s; stock released, OTP not returned',
       cancelled.order_status === 'cancelled' && cancelled.cancelled_by === 'customer' && !('delivery_otp' in cancelled)
       && (await V('VAR-1-1')).reserved_quantity === shelfBefore - 1);
    const late = await placeA();
    await db.query(`UPDATE orders SET created_at = NOW() - INTERVAL '5 minutes' WHERE id = $1`, [late.id]);
    await expectError('After the 60 s window the customer cannot cancel', async () =>
      as(custA, `SELECT cancel_my_order($1)`, [late.id]), 'CANCEL_WINDOW_CLOSED');
    const hist = (await as(custA, `SELECT new_status::text s, notes FROM order_status_history WHERE order_id = $1 ORDER BY created_at, id`, [cancelMe.id])).rows;
    ok('Status history is written by the database (placed -> cancelled, with reason)',
       hist.length === 2 && hist[0].s === 'placed' && hist[1].s === 'cancelled' && hist[1].notes === 'Ordered by mistake',
       hist.map(h => h.s).join(' -> '));
    ok('Another customer cannot read that history',
       (await as(custB, `SELECT count(*)::int n FROM order_status_history WHERE order_id = $1`, [cancelMe.id])).rows[0].n === 0);

    // Rider identity
    const lookup = (await as(null, `SELECT rider_lookup('98765 43210') AS r`)).rows[0].r;
    ok('Before sign-in, a number check reveals only "registered" and a first name',
       lookup.registered === true && lookup.first_name === 'Ramesh' && Object.keys(lookup).length === 2);
    ok('An unknown number is reported as not registered', (await as(null, `SELECT rider_lookup('9000000000') AS r`)).rows[0].r.registered === false);
    ok('Anon cannot read the riders table', (await as(null, `SELECT count(*)::int n FROM delivery_partners`)).rows[0].n === 0);
    ok('Customers cannot read riders (phones stay private)', (await as(custA, `SELECT count(*)::int n FROM delivery_partners`)).rows[0].n === 0);
    await expectError('A non-rider number cannot link to a rider', async () =>
      as(notARider, `SELECT link_rider_account()`), 'NOT_A_RIDER');
    const linkedA = (await as(riderUserA, `SELECT link_rider_account() AS r`)).rows[0].r;
    await as(riderUserB, `SELECT link_rider_account()`);
    ok('A rider\'s verified phone links their login to their partner record', linkedA.id === riderA && linkedA.user_id === riderUserA);
    await expectError('Another login with the same digits cannot take over that rider', async () =>
      as(strangerSamePhone, `SELECT link_rider_account()`), 'RIDER_ALREADY_LINKED');
    const ownRows = (await as(riderUserA, `SELECT id FROM delivery_partners`)).rows;
    ok('A rider reads only their own partner record', ownRows.length === 1 && ownRows[0].id === riderA);
    await expectError('Customers cannot add riders', async () =>
      as(custA, `INSERT INTO delivery_partners (name, phone, vehicle_number) VALUES ('x', '+911111111111', 'x')`), 'row-level security');

    // Rider access to orders
    await assign(ordA.id, riderA, 'Ramesh Kumar');
    const viewA = (await as(riderUserA, `SELECT * FROM rider_orders_view`)).rows;
    ok('The assigned rider sees the order in their view, without the delivery OTP',
       viewA.length === 1 && viewA[0].id === ordA.id && !('delivery_otp' in viewA[0]));
    ok('Another rider cannot see it', (await as(riderUserB, `SELECT count(*)::int n FROM rider_orders_view`)).rows[0].n === 0);
    ok('Riders cannot read the orders table itself (where the OTP lives)',
       (await as(riderUserA, `SELECT count(*)::int n FROM orders`)).rows[0].n === 0);
    ok('The assigned rider can read the order\'s items; another rider cannot',
       (await as(riderUserA, `SELECT count(*)::int n FROM order_items WHERE order_id = $1`, [ordA.id])).rows[0].n === 1
       && (await as(riderUserB, `SELECT count(*)::int n FROM order_items WHERE order_id = $1`, [ordA.id])).rows[0].n === 0);
    ok('A rider cannot update the order directly',
       (await as(riderUserA, `UPDATE orders SET order_status = 'delivered' WHERE id = $1`, [ordA.id])).rowCount === 0);
    await expectError('Another rider cannot advance this delivery', async () =>
      as(riderUserB, `SELECT set_delivery_stage($1, 'accepted')`, [ordA.id]), 'NOT_ASSIGNED_TO_YOU');
    await expectError('A customer cannot advance a delivery', async () =>
      as(custA, `SELECT set_delivery_stage($1, 'picked_up')`, [ordA.id]), 'NOT_ASSIGNED_TO_YOU');
    await as(riderUserA, `SELECT set_delivery_stage($1, 'accepted')`, [ordA.id]);
    await as(riderUserA, `SELECT set_delivery_stage($1, 'reached_store')`, [ordA.id]);
    const preShelf = (await V('VAR-1-1')).stock_quantity;
    const picked = (await as(riderUserA, `SELECT set_delivery_stage($1, 'picked_up') AS o`, [ordA.id])).rows[0].o;
    ok('The assigned rider marks pickup: out for delivery, and the shelf stock goes down',
       picked.order_status === 'out_for_delivery' && picked.picked_up_at && (await V('VAR-1-1')).stock_quantity === preShelf - 1);

    // Doorstep OTP
    const otp = (await db.query(`SELECT delivery_otp FROM orders WHERE id = $1`, [ordA.id])).rows[0].delivery_otp;
    const byB = (await as(riderUserB, `SELECT verify_doorstep_otp($1, $2, $3) AS r`, [ordA.id, otp, riderA])).rows[0].r;
    ok('Another rider cannot complete the delivery, even claiming the right rider id and OTP', byB.success === false);
    const wrong = (await as(riderUserA, `SELECT verify_doorstep_otp($1, '0000') AS r`, [ordA.id])).rows[0].r;
    ok('A wrong OTP is counted', wrong.success === false && wrong.remaining_attempts === 2);
    const right = (await as(riderUserA, `SELECT verify_doorstep_otp($1, $2) AS r`, [ordA.id, otp])).rows[0].r;
    const doneRow = (await db.query(`SELECT o.order_status::text s, dp.total_deliveries t FROM orders o JOIN delivery_partners dp ON dp.id = o.rider_id WHERE o.id = $1`, [ordA.id])).rows[0];
    ok('The assigned rider completes the delivery with the right OTP', right.success === true && doneRow.s === 'delivered' && doneRow.t === 1);

    // Hand back / unassign and rider status
    const ordC = await placeA();
    await assign(ordC.id, riderB, 'Suresh Reddy');
    await expectError('A rider cannot hand back someone else\'s order', async () =>
      as(riderUserA, `SELECT release_order_assignment($1)`, [ordC.id]), 'NOT_ASSIGNED_TO_YOU');
    const back = (await as(riderUserB, `SELECT release_order_assignment($1, 'Vehicle issue') AS o`, [ordC.id])).rows[0].o;
    ok('The assigned rider declines: order back to packed, rider details cleared',
       back.order_status === 'packed' && back.rider_id === null && back.rider_name === null);
    const st = (await as(riderUserA, `SELECT set_rider_status($1, 'online') AS r`, [riderA])).rows[0].r;
    ok('A rider sets their own status', st.status === 'online');
    await expectError('A rider cannot change another rider\'s status', async () =>
      as(riderUserA, `SELECT set_rider_status($1, 'offline')`, [riderB]), 'NOT_AUTHORISED');
    await expectError('Anon cannot change rider status', async () =>
      as(null, `SELECT set_rider_status($1, 'offline')`, [riderB]), 'permission denied');
    ok('A rider cannot edit their partner record directly (rating, deliveries)',
       (await as(riderUserA, `UPDATE delivery_partners SET rating = 5, total_deliveries = 999 WHERE id = $1`, [riderA])).rowCount === 0);
    }

    console.log('\n7. Invariants over everything above');
    const inv = (await db.query(`
      SELECT
        (SELECT count(*) FROM product_variants WHERE reserved_quantity < 0 OR stock_quantity < 0 OR reserved_quantity > stock_quantity)::int bad_v,
        (SELECT count(*) FROM products WHERE shared_reserved < 0 OR shared_stock < 0 OR shared_reserved > shared_stock)::int bad_p,
        (SELECT count(*) FROM product_variants pv JOIN products p ON p.id = pv.product_id AND p.inventory_mode = 'variant'
          WHERE pv.reserved_quantity <> COALESCE((SELECT SUM(oi.quantity) FROM order_items oi
                 WHERE oi.variant_id = pv.id AND oi.stock_status = 'reserved'), 0))::int v_mismatch,
        (SELECT count(*) FROM products p WHERE p.inventory_mode = 'shared'
          AND p.shared_reserved <> COALESCE((SELECT SUM(oi.base_quantity) FROM order_items oi
                 WHERE oi.product_id = p.id AND oi.stock_status = 'reserved'), 0))::int p_mismatch,
        (SELECT count(*) FROM product_variants pv JOIN products p ON p.id = pv.product_id AND p.inventory_mode = 'variant'
          WHERE pv.stock_quantity <> COALESCE((SELECT SUM(m.quantity_changed) FROM inventory_movements m
                 WHERE m.variant_id = pv.id AND m.unit = 'pack'), 0))::int v_ledger,
        (SELECT count(*) FROM products p WHERE p.inventory_mode = 'shared'
          AND p.shared_stock <> COALESCE((SELECT SUM(m.quantity_changed) FROM inventory_movements m
                 WHERE m.product_id = p.id AND m.unit = p.stock_base_unit), 0))::int p_ledger`)).rows[0];
    ok('No negative stock anywhere; reserved never exceeds shelf', inv.bad_v === 0 && inv.bad_p === 0);
    ok('Reserved stock equals the sum of open reserved order lines', inv.v_mismatch === 0 && inv.p_mismatch === 0);
    ok('Shelf stock equals the sum of its stock-history movements (ledger balances)', inv.v_ledger === 0 && inv.p_ledger === 0,
       JSON.stringify(inv));
  } catch (e) {
    failed++; results.push('  FAIL  harness error: ' + e.stack);
  } finally {
    console.log('\nResults');
    console.log(results.join('\n'));
    console.log(`\n${passed} passed, ${failed} failed`);
    await pool.end().catch(() => {});
    await db.end().catch(() => {});
    await pgServer.stop().catch(() => {});
    process.exit(failed ? 1 : 0);
  }
})();
