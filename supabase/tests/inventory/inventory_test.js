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

    // ------------------------------------------------------------ Phase 1: ratings and reviews
    console.log('\n9. Phase 1: ratings and reviews');
    {
    const buyer = customers[30], other = customers[31];
    const rvRiderUser = await mkUser(null, '+919876500001');
    const rvRider = (await as(staff, `INSERT INTO delivery_partners (name, phone, vehicle_number) VALUES ('Kiran Das', '+91 98765 00001', 'TS 09 ZZ 1') RETURNING id`)).rows[0].id;
    await as(rvRiderUser, `SELECT link_rider_account()`);
    const milk = await V('VAR-1-1'), chips = await V('VAR-6-1'), onion = await V('VAR-9-1');
    const delivered = async (items, total, ago = null) => {
      const o = await order(buyer, items, { item_total: total });
      await as(staff, `UPDATE orders SET rider_id = $2, rider_name = 'Kiran Das', order_status = 'partner_assigned', delivery_stage = 'assigned' WHERE id = $1`, [o.id, rvRider]);
      await as(rvRiderUser, `SELECT set_delivery_stage($1, 'picked_up')`, [o.id]);
      const otp = (await db.query(`SELECT delivery_otp FROM orders WHERE id = $1`, [o.id])).rows[0].delivery_otp;
      const r = (await as(rvRiderUser, `SELECT verify_doorstep_otp($1, $2) AS r`, [o.id, otp])).rows[0].r;
      if (!r.success) throw new Error('delivery failed: ' + r.error);
      if (ago) await db.query(`UPDATE orders SET delivered_at = NOW() - $2::interval WHERE id = $1`, [o.id, ago]);
      return o;
    };
    const review = (uid, orderId, rider, products) => as(uid, `SELECT submit_order_review($1, $2::jsonb, $3::jsonb) AS r`,
      [orderId, rider ? JSON.stringify(rider) : null, products ? JSON.stringify(products) : null]).then(r => r.rows[0].r);
    const prod = async (sku) => (await db.query(`SELECT p.rating, p.review_count FROM products p JOIN product_variants v ON v.product_id = p.id WHERE v.sku = $1`, [sku])).rows[0];

    const demoReset = await prod('VAR-9-1');
    ok('Demo catalog ratings are replaced by real ones (no reviews yet = no rating)',
       demoReset.rating === null && demoReset.review_count === 0, JSON.stringify(demoReset));

    const undelivered = await order(buyer, [{ variant_id: milk.id, quantity: 1 }], { item_total: Number(milk.selling_price) });
    await expectError('An order cannot be rated before it is delivered', async () =>
      review(buyer, undelivered.id, { rating: 5 }), 'REVIEW_NOT_ALLOWED');

    const o1 = await delivered([{ variant_id: milk.id, quantity: 1 }, { variant_id: chips.id, quantity: 2 }],
      Number(milk.selling_price) + 2 * Number(chips.selling_price));
    await expectError('Another customer cannot rate this order', async () => review(other, o1.id, { rating: 1 }), 'NOT_YOUR_ORDER');
    await expectError('Anon cannot rate', async () => review(null, o1.id, { rating: 1 }), 'permission denied');
    await expectError('Unknown quick-feedback tags are refused', async () =>
      review(buyer, o1.id, { rating: 5, tags: ['bribed_me'] }), 'INVALID_TAG');
    await expectError('Ratings must be 1-5 stars', async () => review(buyer, o1.id, { rating: 6 }), 'INVALID_RATING');
    await expectError('Only products from this order can be reviewed', async () =>
      review(buyer, o1.id, null, [{ variant_id: onion.id, rating: 5 }]), 'NOT_IN_ORDER');

    const res = await review(buyer, o1.id,
      { rating: 5, tags: ['on_time', 'polite'], comment: 'Very kind, called before arriving' },
      [{ variant_id: milk.id, rating: 4, comment: 'Fresh' }, { variant_id: chips.id, rating: 2, comment: 'Packets were crushed' }]);
    ok('The customer rates the rider (stars, tags, comment) and each product',
       res.rider.rating === 5 && res.rider.editable === true && res.products.length === 2 && res.can_review === true);
    const m = await prod('VAR-1-1'), c = await prod('VAR-6-1');
    const rr = (await db.query(`SELECT rating, rating_count FROM delivery_partners WHERE id = $1`, [rvRider])).rows[0];
    ok('Product and rider ratings are recalculated by the database',
       Number(m.rating) === 4 && m.review_count === 1 && Number(c.rating) === 2 && c.review_count === 1
       && Number(rr.rating) === 5 && rr.rating_count === 1,
       `milk ${m.rating}/${m.review_count}, chips ${c.rating}/${c.review_count}, rider ${rr.rating}/${rr.rating_count}`);

    const tk = (await db.query(`SELECT * FROM support_tickets WHERE source_kind = 'product_review' AND order_id = $1`, [o1.id])).rows;
    ok('A 2-star review opens an internal support ticket automatically',
       tk.length === 1 && tk[0].category === 'low_rating' && tk[0].is_internal === true && tk[0].status === 'open',
       tk[0] && `${tk[0].ticket_number}: ${tk[0].subject}`);
    ok('The customer cannot see internal tickets',
       (await as(buyer, `SELECT count(*)::int n FROM support_tickets`)).rows[0].n === 0);
    ok('Staff see the ticket', (await as(staff, `SELECT count(*)::int n FROM support_tickets WHERE id = $1`, [tk[0].id])).rows[0].n === 1);
    await expectError('Customers cannot write reviews directly', async () =>
      as(buyer, `INSERT INTO product_reviews (order_item_id, order_id, product_id, customer_id, rating)
                 SELECT id, order_id, product_id, $2, 5 FROM order_items WHERE order_id = $1 LIMIT 1`, [o1.id, buyer]), 'row-level security');

    // Editing
    const edited = await review(buyer, o1.id, { rating: 2, tags: ['late'], comment: 'Came 40 minutes late' });
    ok('Within 24 hours the customer can edit; the rider rating follows',
       edited.rider.rating === 2 && Number((await db.query(`SELECT rating FROM delivery_partners WHERE id = $1`, [rvRider])).rows[0].rating) === 2);
    ok('Lowering the rider rating to 2 stars opens a ticket for the rider review too',
       (await db.query(`SELECT count(*)::int n FROM support_tickets WHERE source_kind = 'rider_review'`)).rows[0].n === 1);
    await db.query(`UPDATE rider_reviews SET created_at = NOW() - INTERVAL '25 hours' WHERE order_id = $1`, [o1.id]);
    await expectError('After 24 hours a review is final', async () => review(buyer, o1.id, { rating: 5 }), 'REVIEW_LOCKED');
    const lockedState = (await as(buyer, `SELECT my_order_review($1) AS r`, [o1.id])).rows[0].r;
    ok('The app is told which reviews can still be edited', lockedState.rider.editable === false && lockedState.products.every(p => p.editable));

    const old = await delivered([{ variant_id: milk.id, quantity: 1 }], Number(milk.selling_price), '8 days');
    await expectError('Orders cannot be rated more than 7 days after delivery', async () =>
      review(buyer, old.id, { rating: 4 }), 'REVIEW_WINDOW_CLOSED');

    // What riders and the public see
    const fb = (await as(rvRiderUser, `SELECT my_rider_feedback() AS f`)).rows[0].f;
    ok('The rider sees their rating, star counts and feedback tags',
       Number(fb.rating) === 2 && fb.rating_count === 1 && fb.stars['2'] === 1 && fb.tags.late === 1, JSON.stringify(fb.tags));
    ok('…but never written comments or customer identity',
       !JSON.stringify(fb).includes('40 minutes') && fb.recent.every(x => !('comment' in x) && !('customer_id' in x)));
    ok('Riders cannot read the review tables',
       (await as(rvRiderUser, `SELECT count(*)::int n FROM rider_reviews`)).rows[0].n === 0
       && (await as(rvRiderUser, `SELECT count(*)::int n FROM product_reviews`)).rows[0].n === 0);
    const pub = (await as(null, `SELECT * FROM public_product_reviews WHERE variant_id = $1`, [chips.id])).rows;
    ok('Anyone can read product reviews, marked as verified purchases, without customer identity',
       pub.length === 1 && pub[0].verified_purchase === true && !('customer_id' in pub[0]) && pub[0].comment === 'Packets were crushed');

    // Moderation
    const chipsReview = (await db.query(`SELECT id FROM product_reviews WHERE order_id = $1 AND variant_id = $2`, [o1.id, chips.id])).rows[0].id;
    await expectError('Customers cannot hide reviews', async () =>
      as(buyer, `SELECT set_review_hidden('product', $1, true, 'x')`, [chipsReview]), 'NOT_AUTHORISED');
    await expectError('Hiding a review needs a reason', async () =>
      as(staff, `SELECT set_review_hidden('product', $1, true, '')`, [chipsReview]), 'REASON_REQUIRED');
    await as(staff, `SELECT set_review_hidden('product', $1, true, 'Abusive language')`, [chipsReview]);
    const hiddenProd = await prod('VAR-6-1');
    ok('A hidden review disappears publicly and stops counting toward the rating',
       hiddenProd.rating === null && hiddenProd.review_count === 0
       && (await as(null, `SELECT count(*)::int n FROM public_product_reviews WHERE id = $1`, [chipsReview])).rows[0].n === 0);
    await as(staff, `SELECT set_review_hidden('product', $1, false)`, [chipsReview]);
    ok('Restoring it brings the rating back', Number((await prod('VAR-6-1')).rating) === 2);
    const adm = (await as(staff, `SELECT kind, ticket_number FROM admin_reviews WHERE order_id = $1`, [o1.id])).rows;
    ok('Staff get every review with its ticket in the Admin Reviews list',
       adm.length === 3 && adm.filter(a => a.ticket_number).length === 2);
    ok('Customers and anon cannot use the admin review list',
       (await as(buyer, `SELECT count(*)::int n FROM admin_reviews`)).rows[0].n === 0);
    }

    // ------------------------------------------------------------ Phase 2: tips and rider earnings
    console.log('\n10. Phase 2: tips and the rider earnings ledger');
    {
    const buyer = customers[32], other = customers[33];
    const tRiderUser = await mkUser(null, '+919876500002');
    const tRider = (await as(staff, `INSERT INTO delivery_partners (name, phone, vehicle_number) VALUES ('Tara Rao', '+91 98765 00002', 'TS 09 ZZ 2') RETURNING id`)).rows[0].id;
    await as(tRiderUser, `SELECT link_rider_account()`);
    const milk = await V('VAR-1-1');
    const price = Number(milk.selling_price);
    // Acts as the Edge Functions do (service_role).
    async function svc(sql, params = []) {
      const c = await pool.connect();
      try {
        await c.query('BEGIN'); await c.query('SET LOCAL ROLE service_role');
        const r = await c.query(sql, params); await c.query('COMMIT'); return r;
      } catch (e) { await c.query('ROLLBACK').catch(() => {}); throw e; } finally { c.release(); }
    }
    const deliver = async (o) => {
      await as(staff, `UPDATE orders SET rider_id = $2, rider_name = 'Tara Rao', order_status = 'partner_assigned', delivery_stage = 'assigned' WHERE id = $1`, [o.id, tRider]);
      await as(tRiderUser, `SELECT set_delivery_stage($1, 'picked_up')`, [o.id]);
      const otp = (await db.query(`SELECT delivery_otp FROM orders WHERE id = $1`, [o.id])).rows[0].delivery_otp;
      const r = (await as(tRiderUser, `SELECT verify_doorstep_otp($1, $2) AS r`, [o.id, otp])).rows[0].r;
      if (!r.success) throw new Error('delivery failed: ' + r.error);
      return o;
    };
    const ledger = async (tipId) => (await db.query(`SELECT * FROM rider_earnings_ledger WHERE tip_id = $1`, [tipId])).rows;

    // Checkout tips
    const cod = await order(buyer, [{ variant_id: milk.id, quantity: 1 }], { item_total: price, tip_amount: 20 });
    const codTip = (await db.query(`SELECT * FROM tips WHERE order_id = $1`, [cod.id])).rows;
    ok('A checkout tip is saved with the order (COD: cash, waiting for delivery)',
       Number(cod.tip_amount) === 20 && codTip.length === 1 && codTip[0].kind === 'checkout' && codTip[0].amount_paise === 2000
       && codTip[0].transaction_mode === 'cash' && codTip[0].status === 'awaiting_delivery' && codTip[0].rider_id === null);
    await expectError('Checkout tips above ₹500 are refused', async () =>
      order(buyer, [{ variant_id: milk.id, quantity: 1 }], { item_total: price, tip_amount: 501 }), 'INVALID_TIP');
    await expectError('Checkout tips must be whole rupees', async () =>
      order(buyer, [{ variant_id: milk.id, quantity: 1 }], { item_total: price, tip_amount: '10.5' }), 'INVALID_TIP');
    await expectError('The checkout tip cannot be edited afterwards', async () =>
      as(staff, `UPDATE orders SET tip_amount = 400 WHERE id = $1`, [cod.id]), 'ORDER_FIELD_PROTECTED');
    ok('No earnings are credited before delivery', (await ledger(codTip[0].id)).length === 0);
    await deliver(cod);
    const codAfter = (await db.query(`SELECT * FROM tips WHERE id = $1`, [codTip[0].id])).rows[0];
    const codLedger = await ledger(codTip[0].id);
    ok('On delivery the cash tip is collected and credited to the delivering rider',
       codAfter.status === 'collected' && codAfter.rider_id === tRider && codLedger.length === 1
       && codLedger[0].entry_type === 'checkout_tip' && codLedger[0].amount_paise === 2000 && codLedger[0].is_real_money === true
       && codLedger[0].payout_status === 'not_paid_out');
    const upi = await order(buyer, [{ variant_id: milk.id, quantity: 1 }], { item_total: price, tip_amount: 30, payment_method: 'upi', payment_status: 'captured' });
    await deliver(upi);
    const upiLedger = (await db.query(`SELECT l.* FROM rider_earnings_ledger l JOIN tips t ON t.id = l.tip_id WHERE t.order_id = $1`, [upi.id])).rows;
    ok('A tip on a simulated online checkout is credited as NOT real money',
       upiLedger.length === 1 && upiLedger[0].transaction_mode === 'simulated' && upiLedger[0].is_real_money === false);
    const cancelledTip = await order(buyer, [{ variant_id: milk.id, quantity: 1 }], { item_total: price, tip_amount: 15 });
    await as(buyer, `SELECT cancel_my_order($1, 'changed mind')`, [cancelledTip.id]);
    const voided = (await db.query(`SELECT status FROM tips WHERE order_id = $1`, [cancelledTip.id])).rows[0];
    ok('A cancelled order voids its checkout tip (no earnings)', voided.status === 'void'
       && (await db.query(`SELECT count(*)::int n FROM rider_earnings_ledger l JOIN tips t ON t.id = l.tip_id WHERE t.order_id = $1`, [cancelledTip.id])).rows[0].n === 0);

    // Post-delivery tips
    const o = await deliver(await order(buyer, [{ variant_id: milk.id, quantity: 1 }], { item_total: price }));
    const prep = (amt, who = buyer, mode = 'test', orderId = o.id) =>
      svc(`SELECT qb_tip_prepare($1, $2, $3, $4) AS r`, [who, orderId, amt, mode]).then(r => r.rows[0].r);
    await expectError('Customers cannot open tip payments themselves (Edge Function only)', async () =>
      as(buyer, `SELECT qb_tip_prepare($1, $2, 20, 'test')`, [buyer, o.id]), 'permission denied');
    await expectError('Customers cannot mark a tip paid', async () =>
      as(buyer, `SELECT qb_tip_mark_paid('order_x', 'pay_x', 2000, 'test', 'x')`), 'permission denied');
    await expectError('Riders cannot mark a tip paid', async () =>
      as(tRiderUser, `SELECT qb_tip_mark_paid('order_x', 'pay_x', 2000, 'test', 'x')`), 'permission denied');
    await expectError('Live Mode is refused without approval', async () => prep(20, buyer, 'live'), 'LIVE_MODE_DISABLED');
    await expectError('Post-delivery tips above ₹500 are refused', async () => prep(501), 'INVALID_TIP');
    await expectError('Post-delivery tips below ₹1 are refused', async () => prep(0), 'INVALID_TIP');
    await expectError('Only the order owner can tip', async () => prep(20, other), 'NOT_YOUR_ORDER');
    const notDelivered = await order(buyer, [{ variant_id: milk.id, quantity: 1 }], { item_total: price });
    await expectError('An undelivered order cannot be tipped after delivery', async () =>
      prep(20, buyer, 'test', notDelivered.id), 'TIP_NOT_ALLOWED');
    const late = await deliver(await order(buyer, [{ variant_id: milk.id, quantity: 1 }], { item_total: price }));
    await db.query(`UPDATE orders SET delivered_at = NOW() - INTERVAL '49 hours' WHERE id = $1`, [late.id]);
    await expectError('Tips close 48 hours after delivery', async () => prep(20, buyer, 'test', late.id), 'TIP_WINDOW_CLOSED');

    const a1 = await prep(50);
    await svc(`SELECT qb_tip_attach_gateway_order($1, 'order_A1')`, [a1.tip_id]);
    const a2 = await prep(20); // the customer changed the amount: attempt 1 is superseded
    await svc(`SELECT qb_tip_attach_gateway_order($1, 'order_A2')`, [a2.tip_id]);
    const atts = (await db.query(`SELECT razorpay_order_id, status, amount_paise, transaction_mode, rider_id FROM tips WHERE order_id = $1 ORDER BY created_at`, [o.id])).rows;
    ok('A new attempt supersedes the unpaid one; only one is open at a time',
       atts.length === 2 && atts[0].status === 'cancelled' && atts[1].status === 'created' && atts[1].amount_paise === 2000
       && atts[1].transaction_mode === 'test' && atts[1].rider_id === tRider);
    await expectError('The paid amount must match the tip (no tampering)', async () =>
      svc(`SELECT qb_tip_mark_paid('order_A2', 'pay_1', 100, 'test', 'checkout_verify')`), 'TIP_AMOUNT_MISMATCH');
    ok('No earnings before the server verifies the payment', (await ledger(a2.tip_id)).length === 0);

    const failed1 = (await svc(`SELECT qb_tip_mark_failed('order_A2', 'pay_0', 'Card declined') AS r`)).rows[0].r;
    ok('A failed payment is recorded as failed, with no earnings', failed1.status === 'failed' && (await ledger(a2.tip_id)).length === 0);
    const pending = (await svc(`SELECT qb_tip_mark_pending('order_A2', 'pay_1') AS r`)).rows[0].r;
    ok('A retried payment that is only authorised shows as pending', pending.status === 'pending');
    await expectError('No new attempt while a payment is pending', async () => prep(30), 'TIP_PAYMENT_PENDING');
    const paid = (await svc(`SELECT qb_tip_mark_paid('order_A2', 'pay_1', 2000, 'test', 'checkout_verify') AS r`)).rows[0].r;
    const again = (await svc(`SELECT qb_tip_mark_paid('order_A2', 'pay_1', 2000, 'test', 'webhook') AS r`)).rows[0].r;
    const l = await ledger(a2.tip_id);
    ok('Verified payment: tip paid and the rider credited exactly once (webhook retry ignored)',
       paid.status === 'paid' && again.already_processed === true && l.length === 1 && l[0].amount_paise === 2000
       && l[0].entry_type === 'post_delivery_tip' && l[0].rider_id === tRider);
    ok('A Test Mode tip is never counted as real money', l[0].transaction_mode === 'test' && l[0].is_real_money === false);
    const lateFail = (await svc(`SELECT qb_tip_mark_failed('order_A2', 'pay_9', 'late failure event') AS r`)).rows[0].r;
    ok('A late "failed" event never undoes a paid tip', lateFail.status === 'paid');
    await expectError('Only one tip per order', async () => prep(10), 'TIP_ALREADY_PAID');
    const dup = (await svc(`SELECT qb_tip_mark_paid('order_A1', 'pay_2', 5000, 'test', 'webhook') AS r`)).rows[0].r;
    ok('Money for a superseded attempt after a paid tip is flagged for refund, not credited',
       dup.status === 'refund_required' && (await ledger(a1.tip_id)).length === 0);
    ok('The payout total stays zero: payouts are not implemented',
       (await db.query(`SELECT count(*)::int n FROM rider_earnings_ledger WHERE payout_status <> 'not_paid_out'`)).rows[0].n === 0);
    await expectError('The ledger is append-only (even for the database owner)', async () =>
      db.query(`UPDATE rider_earnings_ledger SET amount_paise = 1 WHERE tip_id = $1`, [a2.tip_id]), 'LEDGER_APPEND_ONLY');
    await expectError('The database refuses Live Mode tips outright', async () =>
      db.query(`INSERT INTO tips (order_id, kind, amount_paise, status, transaction_mode, gateway) VALUES ($1, 'post_delivery', 100, 'created', 'live', 'razorpay')`, [o.id]), 'tips_no_live_mode');

    // Webhook de-duplication
    const first = (await svc(`SELECT qb_payment_event_first_seen('evt_1', 'payment.captured', 'order_A2', 'pay_1', '{}'::jsonb) AS r`)).rows[0].r;
    const second = (await svc(`SELECT qb_payment_event_first_seen('evt_1', 'payment.captured', 'order_A2', 'pay_1', '{}'::jsonb) AS r`)).rows[0].r;
    ok('Each webhook event is processed only once', first === true && second === false);

    // What each party can read
    const st = (await as(buyer, `SELECT my_order_tip($1) AS r`, [o.id])).rows[0].r;
    ok('The customer sees the paid tip, its Test Mode label and that tipping is closed',
       st.eligible === false && st.code === 'TIP_ALREADY_PAID' && st.post_delivery_tip.status === 'paid'
       && st.post_delivery_tip.transaction_mode === 'test' && Number(st.post_delivery_tip.amount) === 20);
    await expectError('Another customer cannot read this tip state', async () =>
      as(other, `SELECT my_order_tip($1)`, [o.id]), 'NOT_YOUR_ORDER');
    const earn = (await as(tRiderUser, `SELECT my_rider_earnings() AS r`)).rows[0].r;
    ok('The rider sees earnings with real and not-real money kept apart, and no payouts',
       Number(earn.real_money_total) === 20 && Number(earn.not_real_money_total) === 50 && earn.payouts_enabled === false
       && Number(earn.paid_out_total) === 0 && earn.entries.length === 3, JSON.stringify({ r: earn.real_money_total, t: earn.not_real_money_total }));
    ok('Customers cannot read the earnings ledger', (await as(buyer, `SELECT count(*)::int n FROM rider_earnings_ledger`)).rows[0].n === 0);
    ok('Other customers cannot read someone else\'s tips', (await as(other, `SELECT count(*)::int n FROM tips`)).rows[0].n === 0);
    ok('The rider reads only their own tips', (await as(tRiderUser, `SELECT count(*)::int n FROM tips WHERE rider_id <> $1`, [tRider])).rows[0].n === 0
       && (await as(tRiderUser, `SELECT count(*)::int n FROM tips`)).rows[0].n > 0);
    await expectError('Nobody writes tips directly', async () =>
      as(buyer, `INSERT INTO tips (order_id, kind, amount_paise, status, transaction_mode, gateway) VALUES ($1, 'post_delivery', 100, 'paid', 'test', 'razorpay')`, [o.id]), 'permission denied');
    await expectError('Nobody writes the ledger directly', async () =>
      as(tRiderUser, `INSERT INTO rider_earnings_ledger (rider_id, entry_type, amount_paise, transaction_mode, is_real_money) VALUES ($1, 'post_delivery_tip', 99999, 'live', true)`, [tRider]), 'permission denied');
    ok('Staff see every tip in the admin list; customers see none',
       (await as(staff, `SELECT count(*)::int n FROM admin_tips WHERE order_id = $1`, [o.id])).rows[0].n === 2
       && (await as(buyer, `SELECT count(*)::int n FROM admin_tips`)).rows[0].n === 0);
    ok('Payment webhook events are staff-only', (await as(buyer, `SELECT count(*)::int n FROM payment_events`)).rows[0].n === 0);
    }

    // ------------------------------------------------------------ Phase 3: support tickets and chat
    console.log('\n11. Phase 3: support tickets with live chat');
    {
    const buyer = customers[34], other = customers[35];
    const sRiderUser = await mkUser(null, '+919876500003');
    const sRider = (await as(staff, `INSERT INTO delivery_partners (name, phone, vehicle_number) VALUES ('Sai Kumar', '+91 98765 00003', 'TS 09 ZZ 3') RETURNING id`)).rows[0].id;
    await as(sRiderUser, `SELECT link_rider_account()`);
    const milk = await V('VAR-1-1');
    const price = Number(milk.selling_price);
    const o = await order(buyer, [{ variant_id: milk.id, quantity: 1 }], { item_total: price });
    const otherOrder = await order(other, [{ variant_id: milk.id, quantity: 1 }], { item_total: price });
    const create = (uid, cat, msg, orderId = null, file = null) => as(uid,
      `SELECT create_support_ticket($1, $2, $3, $4) AS r`, [cat, msg, orderId, file]).then(r => r.rows[0].r);
    const send = (uid, tid, body, file = null, internal = false) => as(uid,
      `SELECT send_support_message($1, $2, $3, $4) AS r`, [tid, body, file, internal]).then(r => r.rows[0].r);
    const thread = (uid, tid) => as(uid, `SELECT support_ticket_thread($1) AS r`, [tid]).then(r => r.rows[0].r);
    const mine = (uid) => as(uid, `SELECT my_support_tickets() AS r`).then(r => r.rows[0].r);
    const queue = () => as(staff, `SELECT admin_support_queue() AS r`).then(r => r.rows[0].r);
    const tk = async (id) => (await db.query(`SELECT * FROM support_tickets WHERE id = $1`, [id])).rows[0];

    // Creating tickets
    const t1 = await create(buyer, 'missing_item', 'The bread was not in the bag', o.id);
    const t1row = await tk(t1.ticket_id);
    ok('A customer raises a ticket about their order (high priority, numbered, subject has the order)',
       /^T-\d+$/.test(t1.ticket_number) && t1row.priority === 'high' && t1row.raised_by_role === 'customer'
       && t1row.status === 'open' && t1row.subject.includes(o.order_number));
    await expectError('A customer cannot raise a ticket on someone else\'s order', async () =>
      create(buyer, 'wrong_item', 'not mine', otherOrder.id), 'NOT_YOUR_ORDER');
    await expectError('A damaged item needs a photo', async () =>
      create(buyer, 'damaged_item', 'Eggs broken', o.id), 'PHOTO_REQUIRED');
    await expectError('Order problems need the order', async () =>
      create(buyer, 'late_delivery', 'very late'), 'ORDER_REQUIRED');
    await expectError('An empty message is refused', async () =>
      create(buyer, 'other', '   '), 'MESSAGE_REQUIRED');
    await expectError('Unknown categories are refused', async () =>
      create(buyer, 'free_money', 'hi'), 'INVALID_CATEGORY');
    await expectError('Customers cannot use rider categories', async () =>
      create(buyer, 'vehicle_breakdown', 'my car'), 'NOT_A_RIDER');
    await expectError('A photo must be the sender\'s own upload', async () =>
      create(buyer, 'damaged_item', 'Eggs broken', o.id, `${other}/x.jpg`), 'INVALID_ATTACHMENT');
    const t2 = await create(buyer, 'damaged_item', 'Eggs broken', o.id, `${buyer}/eggs.jpg`);
    ok('A damaged-item ticket with the customer\'s own photo is accepted', !!t2.ticket_id && t2.reused === false);
    const again = await create(buyer, 'missing_item', 'Still missing!', o.id);
    ok('The same problem on the same order goes to the open ticket (no duplicates)',
       again.reused === true && again.ticket_id === t1.ticket_id);
    const gen = await create(buyer, 'payment_refund', 'Charged twice');
    ok('A payment question can be raised without an order', !!gen.ticket_id);
    await expectError('Nobody inserts tickets directly', async () =>
      as(buyer, `INSERT INTO support_tickets (raised_by_role, category, subject) VALUES ('customer', 'other', 'x')`), 'permission denied');
    await expectError('Nobody inserts messages directly', async () =>
      as(buyer, `INSERT INTO support_messages (ticket_id, sender_role, body) VALUES ($1, 'staff', 'fake staff')`, [t1.ticket_id]), 'permission denied');
    await expectError('Staff cannot edit tickets directly either (functions only)', async () =>
      as(staff, `UPDATE support_tickets SET status = 'closed' WHERE id = $1`, [t1.ticket_id]), 'permission denied');

    // Rider tickets
    await expectError('A rider cannot report an issue on a delivery not assigned to them', async () =>
      as(sRiderUser, `SELECT report_delivery_issue($1, 'customer_unreachable', 'no answer')`, [o.id]), 'NOT_');
    await as(staff, `UPDATE orders SET rider_id = $2, rider_name = 'Sai Kumar', order_status = 'partner_assigned', delivery_stage = 'assigned' WHERE id = $1`, [o.id, sRider]);
    await as(sRiderUser, `SELECT set_delivery_stage($1, 'picked_up')`, [o.id]);
    const rt = (await as(sRiderUser, `SELECT report_delivery_issue($1, 'customer_unreachable', 'Called 3 times') AS r`, [o.id])).rows[0].r;
    const rtRow = await tk(rt.ticket_id);
    const flagged = (await db.query(`SELECT delivery_stage FROM orders WHERE id = $1`, [o.id])).rows[0];
    ok('Reporting a delivery issue flags the order AND opens a rider ticket',
       flagged.delivery_stage === 'issue_reported' && rtRow.raised_by_role === 'rider' && rtRow.raised_by_rider === sRider
       && rtRow.priority === 'high');
    const acc = await create(sRiderUser, 'vehicle_breakdown', 'Tyre burst near the store');
    ok('A vehicle breakdown or accident is urgent', (await tk(acc.ticket_id)).priority === 'urgent');
    ok('The rider sees only their own tickets', (await mine(sRiderUser)).length === 2
       && (await as(sRiderUser, `SELECT count(*)::int n FROM support_tickets`)).rows[0].n === 2);
    ok('The customer does not see the rider\'s ticket about their order',
       !(await mine(buyer)).some(t => t.id === rt.ticket_id)
       && (await as(buyer, `SELECT count(*)::int n FROM support_messages WHERE ticket_id = $1`, [rt.ticket_id])).rows[0].n === 0);

    // Conversation
    const sm = await send(staff, t1.ticket_id, 'Sorry! We will refund the bread.');
    const note = await send(staff, t1.ticket_id, 'Picker missed it - check shelf B', null, true);
    const t1b = await tk(t1.ticket_id);
    ok('A staff reply is from "QuickBasket Support" and moves the ticket to in progress',
       sm.sender_role === 'staff' && sm.sender_name === 'QuickBasket Support' && t1b.status === 'in_progress' && !!t1b.assigned_to);
    ok('Message results never include the sender\'s account id', sm.sender_id === undefined);
    const cust = await thread(buyer, t1.ticket_id);
    ok('The customer sees the conversation but never internal notes',
       cust.messages.length === 3 && !cust.messages.some(m => m.is_internal_note) && cust.ticket.raiser_name == null);
    ok('Internal notes are hidden from the customer even when reading the table directly',
       (await as(buyer, `SELECT count(*)::int n FROM support_messages WHERE id = $1`, [note.id])).rows[0].n === 0);
    ok('Staff see internal notes', (await thread(staff, t1.ticket_id)).messages.some(m => m.is_internal_note));
    await expectError('Customers cannot write internal notes', async () =>
      send(buyer, t1.ticket_id, 'secret', null, true), 'NOT_ALLOWED');
    await expectError('Another customer cannot read the ticket', async () => thread(other, t1.ticket_id), 'TICKET_NOT_FOUND');
    await expectError('Another customer cannot post into it', async () => send(other, t1.ticket_id, 'hi'), 'TICKET_NOT_FOUND');
    ok('Another customer reads nothing from the tables',
       (await as(other, `SELECT count(*)::int n FROM support_messages WHERE ticket_id = $1`, [t1.ticket_id])).rows[0].n === 0
       && (await as(other, `SELECT count(*)::int n FROM support_tickets WHERE id = $1`, [t1.ticket_id])).rows[0].n === 0);
    await expectError('A rider cannot read a customer ticket', async () => thread(sRiderUser, t1.ticket_id), 'TICKET_NOT_FOUND');

    // Unread counts
    const u1 = (await mine(buyer)).find(t => t.id === t1.ticket_id);
    ok('The customer has 1 unread reply (internal notes do not count)', u1.unread === 1, `unread=${u1.unread}`);
    await as(buyer, `SELECT mark_support_ticket_read($1)`, [t1.ticket_id]);
    ok('Opening the chat clears the unread count', (await mine(buyer)).find(t => t.id === t1.ticket_id).unread === 0);
    await send(buyer, t1.ticket_id, 'Thanks, when?');
    const q1 = (await queue()).find(t => t.id === t1.ticket_id);
    ok('Staff see the customer\'s new message as unread in the queue, with the customer\'s name',
       q1.unread === 1 && !!q1.raiser_name && q1.order_number === o.order_number);
    ok('The staff queue includes rider tickets and low-rating internal tickets',
       (await queue()).some(t => t.id === rt.ticket_id && t.raiser_name === 'Sai Kumar'));
    await expectError('Customers cannot open the staff queue', async () =>
      as(buyer, `SELECT admin_support_queue()`), 'NOT_ALLOWED');
    await expectError('Customers cannot change ticket status', async () =>
      as(buyer, `SELECT update_support_ticket($1, 'closed')`, [t1.ticket_id]), 'NOT_ALLOWED');

    // Status lifecycle
    await as(staff, `SELECT update_support_ticket($1, 'resolved', 'urgent')`, [t1.ticket_id]);
    const res = await tk(t1.ticket_id);
    const sys = (await thread(buyer, t1.ticket_id)).messages.at(-1);
    ok('Resolving tells the customer in the chat', res.status === 'resolved' && !!res.resolved_at && res.priority === 'urgent'
       && sys.sender_role === 'system' && /resolved/.test(sys.body));
    await send(buyer, t1.ticket_id, 'Refund not received yet');
    ok('A customer reply reopens a resolved ticket', (await tk(t1.ticket_id)).status === 'open');
    await as(staff, `SELECT update_support_ticket($1, 'closed')`, [t1.ticket_id]);
    await expectError('A closed ticket takes no more messages', async () =>
      send(buyer, t1.ticket_id, 'hello?'), 'TICKET_CLOSED');
    const reopenedNew = await create(buyer, 'missing_item', 'Missing again', o.id);
    ok('After closing, the same problem opens a new ticket', reopenedNew.reused === false && reopenedNew.ticket_id !== t1.ticket_id);
    await expectError('Invalid status values are refused', async () =>
      as(staff, `SELECT update_support_ticket($1, 'deleted')`, [t2.ticket_id]), 'INVALID_STATUS');

    // Internal (low rating) tickets: notes only
    const lowRating = (await db.query(`SELECT id FROM support_tickets WHERE is_internal LIMIT 1`)).rows[0];
    if (lowRating) {
      const n = await send(staff, lowRating.id, 'Called the customer, apologised');
      ok('On internal tickets every staff message is an internal note', n.is_internal_note === true);
    }

    // Photos
    const canRead = (uid, name) => as(uid, `SELECT count(*)::int n FROM storage.objects WHERE bucket_id = 'support-attachments' AND name = $1`, [name]).then(r => r.rows[0].n === 1);
    await as(buyer, `INSERT INTO storage.objects (bucket_id, name, owner) VALUES ('support-attachments', $1, $2)`, [`${buyer}/eggs.jpg`, buyer]);
    await expectError('Nobody uploads into another user\'s folder', async () =>
      as(other, `INSERT INTO storage.objects (bucket_id, name, owner) VALUES ('support-attachments', $1, $2)`, [`${buyer}/fake.jpg`, other]), 'row-level security');
    ok('The uploader and staff can open the photo; other customers and riders cannot',
       await canRead(buyer, `${buyer}/eggs.jpg`) && await canRead(staff, `${buyer}/eggs.jpg`)
       && !(await canRead(other, `${buyer}/eggs.jpg`)) && !(await canRead(sRiderUser, `${buyer}/eggs.jpg`)));
    const bucket = (await db.query(`SELECT * FROM storage.buckets WHERE id = 'support-attachments'`)).rows[0];
    ok('The photo bucket is private, images only, 5 MB max',
       bucket.public === false && Number(bucket.file_size_limit) === 5242880 && bucket.allowed_mime_types.includes('image/jpeg'));
    const staffPic = await send(staff, t2.ticket_id, null, `${staff}/label.png`);
    await as(staff, `INSERT INTO storage.objects (bucket_id, name, owner) VALUES ('support-attachments', $1, $2)`, [`${staff}/label.png`, staff]);
    ok('A photo staff post in the chat is visible to that customer only',
       !!staffPic.attachment_path && await canRead(buyer, `${staff}/label.png`) && !(await canRead(other, `${staff}/label.png`)));

    // Staff who also raised the ticket (one account used as customer + admin):
    // the Admin panel's replies still count as Support.
    const own = await create(staff, 'other', 'Testing as a customer');
    const asCustomer = await send(staff, own.ticket_id, 'customer side');
    const asSupport = (await as(staff, `SELECT send_support_message($1, 'admin side', NULL, false, true) AS r`, [own.ticket_id])).rows[0].r;
    ok('With one account as both, the customer app writes as customer and the admin panel as Support',
       asCustomer.sender_role === 'customer' && asSupport.sender_role === 'staff' && asSupport.sender_name === 'QuickBasket Support'
       && (await tk(own.ticket_id)).status === 'in_progress');
    await expectError('Customers cannot pretend to be Support', async () =>
      as(buyer, `SELECT send_support_message($1, 'fake', NULL, false, true)`, [gen.ticket_id]), 'NOT_ALLOWED');

    // Admin page details
    const staffView = (await thread(staff, gen.ticket_id)).ticket;
    const custView = (await thread(buyer, gen.ticket_id)).ticket;
    ok('Staff see the customer\'s phone on a ticket; the customer\'s own view carries no phone or staff names',
       !!staffView.raiser_phone && custView.raiser_phone == null && custView.assigned_name == null);
    const riderView = (await thread(staff, rt.ticket_id)).ticket;
    ok('Staff see the delivery partner\'s phone on a rider ticket', riderView.raiser_phone === '+91 98765 00003' && !!riderView.order_created_at);
    await as(staff, `SELECT update_support_ticket($1, NULL, NULL, true)`, [gen.ticket_id]);
    const afterAssign = await thread(staff, gen.ticket_id);
    ok('Assigning adds "Ticket assigned to …" for staff only',
       afterAssign.messages.some(m => m.is_internal_note && /Ticket assigned to/.test(m.body)) && afterAssign.ticket.assigned_to_me === true
       && !(await thread(buyer, gen.ticket_id)).messages.some(m => /assigned/.test(m.body || '')));
    const before = (await thread(buyer, gen.ticket_id)).messages.length;
    await as(staff, `SELECT update_support_ticket($1, 'in_progress')`, [gen.ticket_id]);
    await as(staff, `SELECT update_support_ticket($1, 'in_progress')`, [gen.ticket_id]);
    ok('Choosing the same status again does not repeat the chat note', (await thread(buyer, gen.ticket_id)).messages.length === before + 1);

    // Spam limit
    let slowed = false;
    for (let i = 0; i < 40 && !slowed; i++) {
      try { await send(buyer, gen.ticket_id, `msg ${i}`); } catch (e) { slowed = /SLOW_DOWN/.test(e.message); }
    }
    ok('Message flooding is slowed down', slowed);
    ok('Anon reads no tickets or messages',
       (await as(null, `SELECT count(*)::int n FROM support_messages`).catch(() => ({ rows: [{ n: 0 }] }))).rows[0].n === 0);
    ok('Support chat is published for Realtime',
       (await db.query(`SELECT count(*)::int n FROM pg_publication_tables WHERE pubname = 'supabase_realtime' AND tablename IN ('support_messages', 'support_tickets')`)).rows[0].n === 2);
    }

    // ------------------------------------------------------------ Phase 4: rider <-> customer chat
    console.log('\n12. Phase 4: rider and customer chat');
    {
    const buyer = customers[36], other = customers[37];
    const r1User = await mkUser(null, '+919876500004');
    const r2User = await mkUser(null, '+919876500005');
    const r1 = (await as(staff, `INSERT INTO delivery_partners (name, phone, vehicle_number) VALUES ('Ravi Teja', '+91 98765 00004', 'TS 09 ZZ 4') RETURNING id`)).rows[0].id;
    const r2 = (await as(staff, `INSERT INTO delivery_partners (name, phone, vehicle_number) VALUES ('Anil Rao', '+91 98765 00005', 'TS 09 ZZ 5') RETURNING id`)).rows[0].id;
    await as(r1User, `SELECT link_rider_account()`);
    await as(r2User, `SELECT link_rider_account()`);
    const milk = await V('VAR-1-1');
    const price = Number(milk.selling_price);
    const o = await order(buyer, [{ variant_id: milk.id, quantity: 1 }], { item_total: price });
    const chat = (uid, id = o.id) => as(uid, `SELECT order_chat($1) AS r`, [id]).then(r => r.rows[0].r);
    const say = (uid, body, id = o.id) => as(uid, `SELECT send_order_chat($1, $2) AS r`, [id, body]).then(r => r.rows[0].r);
    const unread = (uid) => as(uid, `SELECT my_order_chat_unread() AS r`).then(r => r.rows[0].r);
    const assign = (rid, name) => as(staff, `UPDATE orders SET rider_id = $2, rider_name = $3, order_status = 'partner_assigned', delivery_stage = 'assigned' WHERE id = $1`, [o.id, rid, name]);

    const before = await chat(buyer);
    ok('Before a rider is assigned the chat is visible but closed', before.can_send === false && before.messages.length === 0
       && /assigned/.test(before.closed_reason));
    await expectError('Nobody can send before a rider is assigned', async () => say(buyer, 'hello'), 'CHAT_CLOSED');
    await expectError('A rider not on the order cannot open its chat', async () => chat(r1User), 'NOT_YOUR_ORDER');

    await assign(r1, 'Ravi Teja');
    const c1 = await chat(buyer);
    ok('Once a rider is assigned the customer can chat and sees only the rider\'s first name',
       c1.can_send === true && c1.rider_name === 'Ravi' && c1.customer_name == null);
    const m1 = await say(buyer, 'Please ring the bell twice');
    ok('A customer message is saved as "customer" and never returns account ids',
       m1.sender_role === 'customer' && m1.mine === true && m1.sender_id === undefined && m1.rider_id === undefined);
    const rc = await chat(r1User);
    ok('The assigned rider reads it, with an unread count, and sees the customer\'s first name only',
       rc.messages.length === 1 && rc.messages[0].mine === false && rc.unread === 1 && rc.rider_name == null
       && !!rc.customer_name && !/\s/.test(rc.customer_name));
    const ru = await unread(r1User);
    ok('The rider\'s unread list shows the order', ru.length === 1 && ru[0].order_id === o.id && ru[0].unread === 1);
    await as(r1User, `SELECT mark_order_chat_read($1)`, [o.id]);
    ok('Marking read clears the rider\'s unread count', (await chat(r1User)).unread === 0 && (await unread(r1User)).length === 0);
    await say(r1User, 'On my way, 5 minutes');
    ok('The customer gets the rider\'s reply as unread', (await chat(buyer)).unread === 1 && (await unread(buyer)).length === 1);

    // Privacy
    const p1 = await say(r1User, 'Call me on +91 98765 43210 or 9876543210');
    ok('Phone numbers typed in chat are hidden', !/\d{6,}/.test(p1.body.replace(/\s/g, '')) && /contact hidden/.test(p1.body) && p1.redacted === true);
    const p2 = await say(buyer, 'mail me at someone@example.com');
    ok('E-mail addresses typed in chat are hidden', !/@/.test(p2.body) && p2.redacted === true);
    const otp = (await db.query(`SELECT delivery_otp FROM orders WHERE id = $1`, [o.id])).rows[0].delivery_otp;
    const p3 = await say(buyer, `my OTP is ${otp}`);
    ok('The delivery OTP is never sent through chat', !p3.body.includes(otp) && /OTP hidden/.test(p3.body));
    const p4 = await say(buyer, 'Flat 302, 2nd floor, order total 250');
    ok('Ordinary short numbers (flat, floor, amount) are kept', p4.body === 'Flat 302, 2nd floor, order total 250' && p4.redacted === false);
    await expectError('An empty message is refused', async () => say(buyer, '   '), 'MESSAGE_REQUIRED');
    await expectError('Overlong messages are refused', async () => say(buyer, 'x'.repeat(501)), 'MESSAGE_TOO_LONG');

    // Who else can see it
    await expectError('Another customer cannot read the chat', async () => chat(other), 'NOT_YOUR_ORDER');
    await expectError('Another customer cannot post into it', async () => say(other, 'hi'), 'NOT_YOUR_ORDER');
    await expectError('A different rider cannot read it', async () => chat(r2User), 'NOT_YOUR_ORDER');
    ok('Outsiders read nothing from the table directly',
       (await as(other, `SELECT count(*)::int n FROM order_chat_messages`)).rows[0].n === 0
       && (await as(r2User, `SELECT count(*)::int n FROM order_chat_messages`)).rows[0].n === 0);
    const sc = await chat(staff);
    ok('Staff can read the whole chat (for disputes) with both first names', sc.messages.length >= 6 && sc.can_send === false
       && sc.rider_name === 'Ravi' && !!sc.customer_name);
    await expectError('Staff cannot write in a delivery chat', async () => say(staff, 'hello'), 'NOT_ALLOWED');
    await expectError('Nobody inserts directly into the chat table', async () =>
      as(buyer, `INSERT INTO order_chat_messages (order_id, sender_role, body) VALUES ($1, 'rider', 'fake rider')`, [o.id]), 'permission denied');
    await expectError('Nobody edits chat messages', async () =>
      as(buyer, `UPDATE order_chat_messages SET body = 'changed' WHERE order_id = $1`, [o.id]), 'permission denied');

    // Reassignment
    await assign(r2, 'Anil Rao');
    await expectError('The previous rider loses access as soon as the order is reassigned', async () => chat(r1User), 'NOT_YOUR_ORDER');
    ok('…and reads nothing from the table', (await as(r1User, `SELECT count(*)::int n FROM order_chat_messages`)).rows[0].n === 0);
    const n2 = await chat(r2User);
    ok('The new rider starts with a fresh chat (does not see the earlier conversation)', n2.messages.length === 0 && n2.can_send === true);
    await say(r2User, 'Hi, I have your order now');
    ok('The customer still sees everything, now with the new rider\'s name',
       (await chat(buyer)).messages.length >= 7 && (await chat(buyer)).rider_name === 'Anil');

    // Spam limit
    let slowed = false;
    for (let i = 0; i < 30 && !slowed; i++) {
      try { await say(r2User, `ping ${i}`); } catch (e) { slowed = /SLOW_DOWN/.test(e.message); }
    }
    ok('Message flooding is slowed down', slowed);

    // After delivery
    await db.query(`UPDATE orders SET order_status = 'delivered' WHERE id = $1`, [o.id]);
    const done = await chat(buyer);
    ok('After delivery the chat is read-only for both sides', done.can_send === false && /delivered/i.test(done.closed_reason)
       && done.messages.length > 0);
    await expectError('Nobody can send after delivery', async () => say(buyer, 'thanks'), 'CHAT_CLOSED');
    ok('Delivered orders drop out of the unread list', (await unread(buyer)).length === 0);
    ok('Anon reads no chat messages',
       (await as(null, `SELECT count(*)::int n FROM order_chat_messages`).catch(() => ({ rows: [{ n: 0 }] }))).rows[0].n === 0);
    ok('Order chat is published for Realtime',
       (await db.query(`SELECT count(*)::int n FROM pg_publication_tables WHERE pubname = 'supabase_realtime' AND tablename = 'order_chat_messages'`)).rows[0].n === 1);
    }

    // ------------------------------------------------------------ coupon orders
    console.log('\n13. Orders with a coupon discount');
    {
    const buyer = customers[38];
    const milk = await V('VAR-1-1');
    const price = Number(milk.selling_price);
    let placed = null, err = '';
    try {
      placed = await order(buyer, [{ variant_id: milk.id, quantity: 3 }],
        { item_total: price * 3, discount_amount: 50, delivery_fee: 0, taxes: 5, grand_total: price * 3 + 5 - 50, tip_amount: 10 });
    } catch (e) { err = e.message; }
    ok('An order with a coupon discount and a tip is placed', !!placed, err);
    if (placed) {
      let accErr = '';
      try { await setStatus(staff, placed.id, `order_status = 'confirmed'`); } catch (e) { accErr = e.message; }
      ok('Staff can accept the coupon order', accErr === '' &&
         (await db.query(`SELECT order_status FROM orders WHERE id = $1`, [placed.id])).rows[0].order_status === 'confirmed', accErr);
    }
    }

    // ------------------------------------------------------------ Phase 5: no phone numbers between customer and rider
    console.log('\n14. Phase 5: customer and rider never see each other\'s phone number');
    {
    const buyer = customers[39];
    const rUser = await mkUser(null, '+919876500006');
    const rid = (await as(staff, `INSERT INTO delivery_partners (name, phone, vehicle_number) VALUES ('Kiran Das', '+91 98765 00006', 'TS 09 ZZ 6') RETURNING id`)).rows[0].id;
    await as(rUser, `SELECT link_rider_account()`);
    const milk = await V('VAR-1-1');
    const o = await order(buyer, [{ variant_id: milk.id, quantity: 1 }], { item_total: Number(milk.selling_price) });
    await as(staff, `UPDATE orders SET rider_id = $2, rider_name = 'Kiran Das', rider_phone = '+91 98765 00006', order_status = 'partner_assigned', delivery_stage = 'assigned' WHERE id = $1`, [o.id, rid]);
    ok('Assigning a rider does not store the rider\'s phone on the order',
       (await db.query(`SELECT rider_phone FROM orders WHERE id = $1`, [o.id])).rows[0].rider_phone === null);
    const mine = (await as(buyer, `SELECT * FROM orders WHERE id = $1`, [o.id])).rows[0];
    ok('The customer sees the rider\'s name but no phone number', mine.rider_name === 'Kiran Das' && mine.rider_phone === null);
    ok('The customer cannot read delivery partner records (phone numbers)',
       (await as(buyer, `SELECT count(*)::int n FROM delivery_partners`)).rows[0].n === 0);
    ok('The rider cannot read the customer\'s profile (phone number)',
       (await as(rUser, `SELECT count(*)::int n FROM profiles WHERE id = $1`, [buyer])).rows[0].n === 0);
    ok('The rider cannot read the customer\'s saved addresses',
       (await as(rUser, `SELECT count(*)::int n FROM user_addresses WHERE user_id = $1`, [buyer])).rows[0].n === 0);
    const rv = (await as(rUser, `SELECT * FROM rider_orders_view WHERE id = $1`, [o.id])).rows[0];
    ok('The rider\'s order view has no customer phone (and no OTP)',
       !!rv && !Object.keys(rv).some(k => /phone/.test(k) && k !== 'rider_phone') && rv.rider_phone === null && !('delivery_otp' in rv));
    ok('Staff can still look up the rider\'s number',
       (await as(staff, `SELECT phone FROM delivery_partners WHERE id = $1`, [rid])).rows[0].phone === '+91 98765 00006');
    await db.query(`UPDATE orders SET rider_phone = '+91 99999 99999' WHERE id = $1`, [o.id]);
    ok('Even a direct database write cannot put a phone number back on the order',
       (await db.query(`SELECT rider_phone FROM orders WHERE id = $1`, [o.id])).rows[0].rider_phone === null);
    const t = (await as(rUser, `SELECT report_delivery_issue($1, 'customer_unreachable', 'No answer on chat') AS r`, [o.id])).rows[0].r;
    ok('"Customer not responding" alerts the store with a high-priority ticket',
       /^T-\d+$/.test(t.ticket_number)
       && (await db.query(`SELECT priority FROM support_tickets WHERE id = $1`, [t.ticket_id])).rows[0].priority === 'high');
    }

    // ------------------------------------------------------------ Ticket resolutions: replacement and refund
    console.log('\n15. Ticket resolutions: replacement and refund');
    {
    const cust = await mkUser(null, '+919876500101');
    const other = await mkUser(null, '+919876500102');
    const milk = await V('VAR-1-1'), tea = await V('VAR-16-1');
    const mp = Number(milk.selling_price), tp = Number(tea.selling_price);
    const itemTotal = mp * 2 + tp;
    // Coupon of Rs 20 on a COD order; Rs 10 tip.
    const o = await order(cust, [{ variant_id: milk.id, quantity: 2 }, { variant_id: tea.id, quantity: 1 }],
      { item_total: itemTotal, discount_amount: 20, delivery_fee: 0, taxes: 5, grand_total: itemTotal + 5 - 20 + 10, tip_amount: 10 });
    const lines = (await db.query(`SELECT * FROM order_items WHERE order_id = $1`, [o.id])).rows;
    const milkLine = lines.find(l => l.variant_id === milk.id), teaLine = lines.find(l => l.variant_id === tea.id);
    const tk = (await as(cust, `SELECT create_support_ticket('damaged_item', 'Milk packet burst', $1, $2) AS r`, [o.id, `${cust}/milk.jpg`])).rows[0].r;
    const opts = (uid = staff) => as(uid, `SELECT ticket_resolution_options($1) AS r`, [tk.ticket_id]).then(r => r.rows[0].r);
    const resolve = (kind, items, note = null, uid = staff, tid = tk.ticket_id) =>
      as(uid, `SELECT resolve_support_ticket($1, $2, $3::jsonb, $4) AS r`, [tid, kind, JSON.stringify(items), note]).then(r => r.rows[0].r);
    const msgs = async (uid = cust) => (await as(uid, `SELECT support_ticket_thread($1) AS r`, [tk.ticket_id])).rows[0].r.messages;
    const ticketRow = async () => (await db.query(`SELECT * FROM support_tickets WHERE id = $1`, [tk.ticket_id])).rows[0];

    const o0 = await opts();
    ok('Before delivery, staff see the items but cannot resolve yet', o0.can_resolve === false && /delivered/.test(o0.reason) && o0.items.length === 2);
    await expectError('Nothing can be resolved before the order is delivered', async () =>
      resolve('refund', [{ order_item_id: milkLine.id, quantity: 1 }]), 'ORDER_NOT_DELIVERED');
    await db.query(`UPDATE orders SET order_status = 'delivered' WHERE id = $1`, [o.id]);
    const o1 = await opts();
    const milkOpt = o1.items.find(i => i.order_item_id === milkLine.id);
    ok('After delivery staff can resolve; each line shows what is left and the refund per item',
       o1.can_resolve === true && milkOpt.remaining === 2 && milkOpt.refund_each_paise > 0 && milkOpt.refund_each_paise < mp * 100
       && o1.order.is_real_money === true);
    await expectError('Customers cannot see resolution options', async () => opts(cust), 'NOT_ALLOWED');
    await expectError('Customers cannot resolve their own ticket', async () =>
      resolve('refund', [{ order_item_id: milkLine.id, quantity: 1 }], null, cust), 'NOT_ALLOWED');

    // Replacement
    const milkBefore = (await V('VAR-1-1')).reserved_quantity;
    const rep = await resolve('replacement', [{ order_item_id: milkLine.id, quantity: 1 }], 'Packet burst in transit');
    const ro = (await db.query(`SELECT * FROM orders WHERE id = $1`, [rep.replacement_order_id])).rows[0];
    ok('A replacement creates a free order for the same customer and address, linked to the original',
       ro.user_id === cust && ro.address_id === o.address_id && Number(ro.grand_total) === 0 && ro.payment_method === 'replacement'
       && ro.replacement_for === o.id && ro.order_number === o.order_number + '-R1' && Number(ro.discount_amount) === Number(ro.item_total));
    ok('…and reserves the stock for it', (await V('VAR-1-1')).reserved_quantity === milkBefore + 1);
    ok('The customer can see and track the replacement order',
       (await as(cust, `SELECT count(*)::int n FROM orders WHERE id = $1`, [ro.id])).rows[0].n === 1);
    const m1 = await msgs();
    ok('The customer is told in the ticket, without staff names or internal notes',
       m1.some(m => /free replacement/.test(m.body || '') && m.body.includes(`under order ${o.order_number} in`) && !m.body.includes(ro.order_number)) && !m1.some(m => m.is_internal_note));
    ok('Staff see an internal note of who did it and why',
       (await msgs(staff)).some(m => m.is_internal_note && /created replacement order/.test(m.body) && /Packet burst/.test(m.body)));
    ok('The ticket moves to in progress while the replacement is on its way', (await ticketRow()).status === 'in_progress');

    // Quantity limits
    await expectError('An item cannot be replaced/refunded more times than it was ordered', async () =>
      resolve('replacement', [{ order_item_id: milkLine.id, quantity: 2 }]), 'QUANTITY_TOO_HIGH');
    await expectError('Items from another order are refused', async () =>
      resolve('refund', [{ order_item_id: (await db.query(`SELECT id FROM order_items WHERE order_id <> $1 LIMIT 1`, [o.id])).rows[0].id, quantity: 1 }]), 'NOT_IN_ORDER');
    await expectError('Bad quantities are refused', async () =>
      resolve('refund', [{ order_item_id: teaLine.id, quantity: 'lots' }]), 'INVALID_QUANTITY');

    // Refund (COD = real money due)
    const ratio = 20 / itemTotal;
    const ref = await resolve('refund', [{ order_item_id: milkLine.id, quantity: 1 }]);
    ok('A refund is worked out by the server: price minus its share of the coupon',
       ref.amount_paise === Math.round(mp * (1 - ratio) * 100) && ref.status === 'pending' && ref.is_real_money === true);
    ok('The customer is told the refund amount', (await msgs()).some(m => /Refund of ₹/.test(m.body || '') && /approved/.test(m.body)));
    ok('Milk is now fully used (1 replaced + 1 refunded)', (await opts()).items.find(i => i.order_item_id === milkLine.id).remaining === 0);
    await expectError('…so it cannot be refunded again', async () =>
      resolve('refund', [{ order_item_id: milkLine.id, quantity: 1 }]), 'QUANTITY_TOO_HIGH');
    await expectError('A COD refund must say how it was paid', async () =>
      as(staff, `SELECT mark_refund_paid($1, 'simulated')`, [ref.id]), 'INVALID_KIND');
    await expectError('Customers cannot mark refunds as paid', async () =>
      as(cust, `SELECT mark_refund_paid($1, 'upi', 'x')`, [ref.id]), 'NOT_ALLOWED');
    await as(staff, `SELECT mark_refund_paid($1, 'upi', 'UPI-REF-123')`, [ref.id]);
    const paid = (await db.query(`SELECT * FROM ticket_resolutions WHERE id = $1`, [ref.id])).rows[0];
    ok('Staff record the UPI refund; the customer sees it with the reference',
       paid.status === 'completed' && paid.payout_method === 'upi'
       && (await msgs()).some(m => /sent by UPI \(reference UPI-REF-123\)/.test(m.body || '')));
    await expectError('A refund cannot be marked paid twice', async () =>
      as(staff, `SELECT mark_refund_paid($1, 'upi', 'again')`, [ref.id]), 'REFUND_NOT_PENDING');
    ok('The ticket stays open while the replacement is still on its way', (await ticketRow()).status === 'in_progress');

    // Replacement delivered -> everything done -> ticket resolved
    await db.query(`UPDATE orders SET order_status = 'delivered' WHERE id = $1`, [ro.id]);
    const repRow = (await db.query(`SELECT status FROM ticket_resolutions WHERE id = $1`, [rep.id])).rows[0];
    ok('When the replacement is delivered the resolution completes and the ticket is resolved',
       repRow.status === 'completed' && (await ticketRow()).status === 'resolved'
       && (await msgs()).some(m => m.body === `Your replacement for order ${o.order_number} was delivered.`));

    // Cancelled replacement frees the item again
    const rep2 = await resolve('replacement', [{ order_item_id: teaLine.id, quantity: 1 }]);
    await db.query(`UPDATE orders SET order_status = 'cancelled', cancelled_by = 'admin' WHERE id = $1`, [rep2.replacement_order_id]);
    ok('Cancelling a replacement order cancels the resolution and frees the item',
       (await db.query(`SELECT status FROM ticket_resolutions WHERE id = $1`, [rep2.id])).rows[0].status === 'cancelled'
       && (await opts()).items.find(i => i.order_item_id === teaLine.id).remaining === 1);

    // Refund cap and withdrawing
    const ref2 = await resolve('refund', [{ order_item_id: teaLine.id, quantity: 1 }]);
    const totalRefunds = (await db.query(`SELECT COALESCE(SUM(amount_paise),0)::int s FROM ticket_resolutions WHERE order_id = $1 AND kind = 'refund' AND status <> 'cancelled'`, [o.id])).rows[0].s;
    ok('Refunds never exceed what the customer paid (tip excluded)', totalRefunds <= Math.round((itemTotal + 5 - 20) * 100));
    await expectError('Withdrawing a refund needs a reason', async () =>
      as(staff, `SELECT cancel_ticket_resolution($1, '  ')`, [ref2.id]), 'REASON_REQUIRED');
    await as(staff, `SELECT cancel_ticket_resolution($1, 'Customer found the item')`, [ref2.id]);
    ok('A due refund can be withdrawn with a reason; the customer is told',
       (await db.query(`SELECT status FROM ticket_resolutions WHERE id = $1`, [ref2.id])).rows[0].status === 'cancelled'
       && (await msgs()).some(m => /withdrawn: Customer found the item/.test(m.body || '')));
    await expectError('A replacement is withdrawn by cancelling its order, not here', async () =>
      as(staff, `SELECT cancel_ticket_resolution($1, 'no')`, [rep.id]), 'NOT_ALLOWED');

    // Test Mode (online) order: refund is not real money
    const on = await order(other, [{ variant_id: milk.id, quantity: 1 }],
      { item_total: mp, grand_total: mp, payment_method: 'razorpay', payment_status: 'captured' });
    await db.query(`UPDATE orders SET order_status = 'delivered' WHERE id = $1`, [on.id]);
    const onLine = (await db.query(`SELECT id FROM order_items WHERE order_id = $1`, [on.id])).rows[0];
    const tk2 = (await as(other, `SELECT create_support_ticket('missing_item', 'Milk missing', $1) AS r`, [on.id])).rows[0].r;
    const ref3 = await resolve('refund', [{ order_item_id: onLine.id, quantity: 1 }], null, staff, tk2.ticket_id);
    await as(staff, `SELECT mark_refund_paid($1, 'upi', 'x')`, [ref3.id]);
    const r3 = (await db.query(`SELECT * FROM ticket_resolutions WHERE id = $1`, [ref3.id])).rows[0];
    const m3 = (await as(other, `SELECT support_ticket_thread($1) AS r`, [tk2.ticket_id])).rows[0].r.messages;
    ok('An online (Test Mode) order\'s refund is recorded as Test Mode, never real money',
       r3.is_real_money === false && r3.payout_method === 'simulated' && m3.some(m => /no real money/i.test(m.body || '')));
    ok('…and with nothing else pending the ticket is resolved',
       (await db.query(`SELECT status FROM support_tickets WHERE id = $1`, [tk2.ticket_id])).rows[0].status === 'resolved');

    // Out of stock replacement leaves nothing behind
    const short = await order(other, [{ variant_id: tea.id, quantity: 1 }], { item_total: tp });
    await db.query(`UPDATE orders SET order_status = 'delivered' WHERE id = $1`, [short.id]);
    const shortLine = (await db.query(`SELECT id FROM order_items WHERE order_id = $1`, [short.id])).rows[0];
    const tk3 = (await as(other, `SELECT create_support_ticket('wrong_item', 'Wrong tea', $1) AS r`, [short.id])).rows[0].r;
    // Sell out the tea with a real order (stock rules stay intact), cancel it afterwards.
    const teaNow = await V('VAR-16-1');
    const avail = teaNow.stock_quantity - teaNow.reserved_quantity;
    const hoard = avail > 0 ? await order(other, [{ variant_id: tea.id, quantity: avail }], { item_total: tp * avail }) : null;
    const before = (await db.query(`SELECT count(*)::int n FROM ticket_resolutions`)).rows[0].n;
    await expectError('No stock: the replacement is refused (offer a refund instead)', async () =>
      resolve('replacement', [{ order_item_id: shortLine.id, quantity: 1 }], null, staff, tk3.ticket_id), 'INSUFFICIENT_STOCK');
    ok('…and nothing was saved', (await db.query(`SELECT count(*)::int n FROM ticket_resolutions`)).rows[0].n === before);
    if (hoard) await db.query(`UPDATE orders SET order_status = 'cancelled', cancelled_by = 'admin' WHERE id = $1`, [hoard.id]);

    // Rider tickets, direct writes, fake replacement orders
    await expectError('Customers cannot place free "replacement" orders themselves', async () =>
      order(other, [{ variant_id: milk.id, quantity: 1 }], { item_total: mp, grand_total: 0, payment_method: 'replacement' }), 'NOT_ALLOWED');
    await expectError('Nobody writes resolutions directly', async () =>
      as(staff, `INSERT INTO ticket_resolutions (ticket_id, order_id, kind, amount_paise) VALUES ($1, $2, 'refund', 99999)`, [tk.ticket_id, o.id]), 'permission denied');
    ok('Customers cannot read the resolutions table',
       (await as(cust, `SELECT count(*)::int n FROM ticket_resolutions`)).rows[0].n === 0);
    }

    // ------------------------------------------------------------ Replacements shown under the original order
    console.log('\n16. Replacements under the original order');
    {
    const cust = await mkUser(null, '+919876500201');
    const other = await mkUser(null, '+919876500202');
    const riderUser = await mkUser(null, '+919876500203');
    const rider = (await as(staff, `INSERT INTO delivery_partners (name, phone, vehicle_number) VALUES ('Vijay Rao', '+91 98765 00203', 'TS 09 ZZ 9') RETURNING id`)).rows[0].id;
    await as(riderUser, `SELECT link_rider_account()`);
    const milk = await V('VAR-1-1');
    const mp = Number(milk.selling_price);
    const row = async (id) => (await db.query(`SELECT * FROM orders WHERE id = $1`, [id])).rows[0];
    const resolve = (tid, kind, item, qty = 1) => as(staff, `SELECT resolve_support_ticket($1, $2, $3::jsonb, NULL) AS r`,
      [tid, kind, JSON.stringify([{ order_item_id: item, quantity: qty }])]).then(r => r.rows[0].r);
    const ticket = (uid, orderId) => as(uid, `SELECT create_support_ticket('missing_item', 'Not in the bag', $1) AS r`, [orderId]).then(r => r.rows[0].r);
    const refunds = (uid) => as(uid, `SELECT my_order_refunds() AS r`).then(r => r.rows[0].r);
    const assign = (id) => as(staff, `UPDATE orders SET rider_id = $2, rider_name = 'Vijay Rao', order_status = 'partner_assigned', delivery_stage = 'assigned' WHERE id = $1`, [id, rider]);
    const verify = (id, otp) => as(riderUser, `SELECT verify_doorstep_otp($1, $2) AS r`, [id, otp]).then(r => r.rows[0].r);

    const o = await order(cust, [{ variant_id: milk.id, quantity: 8 }], { item_total: mp * 8, grand_total: mp * 8 });
    await assign(o.id);
    await as(riderUser, `SELECT set_delivery_stage($1, 'picked_up')`, [o.id]);
    const oOtp = (await row(o.id)).delivery_otp;
    ok('The original is delivered with its own OTP', (await verify(o.id, oOtp)).success === true);
    const line = (await items(o.id))[0];
    const tk = await ticket(cust, o.id);

    // 1. Relationship, not the number
    const rep = await resolve(tk.ticket_id, 'replacement', line.id);
    const r1 = await row(rep.replacement_order_id);
    ok('A replacement is linked by replacement_for and carries the original order number for display',
       r1.replacement_for === o.id && r1.original_order_number === o.order_number);
    const lookalike = await order(cust, [{ variant_id: milk.id, quantity: 1 }], { item_total: mp, order_number: `${o.order_number}-R9` });
    const la = await row(lookalike.id);
    ok('An ordinary order whose number merely ends in -R9 is not a replacement', la.replacement_for === null && la.original_order_number === null);
    await as(staff, `UPDATE orders SET original_order_number = 'QB-FAKE' WHERE id = $1`, [lookalike.id]);
    ok('The display number cannot be faked on an ordinary order', (await row(lookalike.id)).original_order_number === null);

    // 2. Separate secure OTP
    ok('The replacement has its own 4-digit OTP, different from the original order',
       /^[1-9][0-9]{3}$/.test(r1.delivery_otp) && r1.delivery_otp !== oOtp && r1.otp_attempts === 0);
    const otps = [oOtp, r1.delivery_otp];
    for (let i = 0; i < 4; i++) otps.push((await row((await resolve(tk.ticket_id, 'replacement', line.id)).replacement_order_id)).delivery_otp);
    ok('Every replacement of an order gets a different OTP', new Set(otps).size === otps.length, `${otps.length} codes`);
    await db.query(`UPDATE orders SET order_status = 'cancelled' WHERE replacement_for = $1 AND id <> $2`, [o.id, r1.id]);
    ok('The staff result of creating a replacement does not contain the OTP', !JSON.stringify(rep).includes('otp'));
    await expectError('Customers cannot generate or read codes through the helper', async () =>
      as(cust, `SELECT qb_secure_delivery_otp($1)`, [o.id]), 'permission denied');
    await assign(r1.id);
    await as(riderUser, `SELECT set_delivery_stage($1, 'picked_up')`, [r1.id]);
    ok('The original order\'s OTP does not work for the replacement', (await verify(r1.id, oOtp)).success === false);
    ok('The failed try counts on the replacement only', (await row(r1.id)).otp_attempts === 1 && (await row(o.id)).otp_attempts === 0);
    const rv = (await as(riderUser, `SELECT * FROM rider_orders_view WHERE id = $1`, [r1.id])).rows[0];
    ok('The rider sees the replacement as its own order, linked to the original, without the OTP',
       rv.order_number === r1.order_number && rv.replacement_for === o.id && rv.original_order_number === o.order_number && !('delivery_otp' in rv));

    // Customer-facing numbers
    const chatNo = async (uid) => (await as(uid, `SELECT order_chat($1) AS r`, [r1.id])).rows[0].r.order_number;
    ok('Delivery chat: the customer sees the original number, the rider the replacement number',
       await chatNo(cust) === o.order_number && await chatNo(riderUser) === r1.order_number);
    await as(riderUser, `SELECT send_order_chat($1, 'At the gate')`, [r1.id]);
    const un = (await as(cust, `SELECT my_order_chat_unread() AS r`)).rows[0].r.find(x => x.order_id === r1.id);
    ok('Unread chat badges name the original order for the customer', un.order_number === o.order_number && un.unread === 1);
    ok('The replacement is delivered with its own OTP', (await verify(r1.id, r1.delivery_otp)).success === true);

    // The customer's replacement timeline reads its own recorded history
    const hist = async (uid, id) => (await as(uid, `SELECT new_status::text s, created_at FROM order_status_history WHERE order_id = $1 ORDER BY created_at`, [id])).rows;
    const h1 = await hist(cust, r1.id);
    ok('The customer reads the replacement\'s own status times, in order',
       JSON.stringify(h1.map(x => x.s)) === JSON.stringify(['placed', 'partner_assigned', 'out_for_delivery', 'delivered']) && h1.every(x => x.created_at),
       h1.map(x => x.s).join(' > '));
    ok('Another customer cannot read them', (await hist(other, r1.id)).length === 0);

    // Ratings and tips stay on the original
    await expectError('A replacement cannot be rated', async () =>
      as(cust, `SELECT submit_order_review($1, $2::jsonb)`, [r1.id, JSON.stringify({ rating: 5, tags: [] })]), 'REPLACEMENT_ORDER');
    await as(cust, `SELECT submit_order_review($1, $2::jsonb)`, [o.id, JSON.stringify({ rating: 5, tags: [] })]);
    ok('…the original still can', (await db.query(`SELECT count(*)::int n FROM rider_reviews WHERE order_id = $1`, [o.id])).rows[0].n === 1);
    const tip = (id) => db.query(`SELECT qb_tip_prepare($1, $2, 20, 'test') AS r`, [cust, id]).then(r => r.rows[0].r);
    await expectError('A replacement cannot be tipped', async () => tip(r1.id), 'REPLACEMENT_ORDER');
    ok('…the original still can', !!(await tip(o.id)).tip_id);

    // Something wrong with the replacement itself
    const tkR = await ticket(cust, r1.id);
    const tkRow = (await db.query(`SELECT subject FROM support_tickets WHERE id = $1`, [tkR.ticket_id])).rows[0];
    const mineT = (await as(cust, `SELECT my_support_tickets() AS r`)).rows[0].r.find(t => t.id === tkR.ticket_id);
    const custT = (await as(cust, `SELECT support_ticket_thread($1) AS r`, [tkR.ticket_id])).rows[0].r.ticket;
    const staffT = (await as(staff, `SELECT support_ticket_thread($1) AS r`, [tkR.ticket_id])).rows[0].r.ticket;
    ok('A ticket about a replacement names the original order for the customer, the replacement for staff',
       tkRow.subject.endsWith(`${o.order_number} (replacement)`) && mineT.order_number === o.order_number
       && custT.order_number === o.order_number && staffT.order_number === r1.order_number);
    ok('Ordinary ticket subjects are unchanged', (await db.query(`SELECT subject FROM support_tickets WHERE id = $1`, [tk.ticket_id])).rows[0].subject.endsWith(o.order_number));
    const rr = await row((await resolve(tkR.ticket_id, 'replacement', (await items(r1.id))[0].id)).replacement_order_id);
    ok('A replacement of a replacement still belongs to the first order', rr.replacement_for === r1.id && rr.original_order_number === o.order_number);
    await as(cust, `SELECT cancel_my_order($1, 'Not needed')`, [rr.id]);
    const rrc = await row(rr.id);
    ok('Cancelling a free replacement is never recorded as a refund',
       rrc.order_status === 'cancelled' && rrc.refund_status === 'none' && rrc.payment_status === 'captured', `${rrc.payment_status}/${rrc.refund_status}`);

    // 3. Refund completed only after actual payment confirmation
    const ref = await resolve(tk.ticket_id, 'refund', line.id);
    const r0 = (await refunds(cust)).find(x => x.id === ref.id);
    ok('An approved refund is "due" for the customer, not refunded', r0.state === 'due' && r0.order_id === o.id && r0.completed_at === null);
    await expectError('A UPI refund needs the transaction id', async () =>
      as(staff, `SELECT mark_refund_paid($1, 'upi', '  ')`, [ref.id]), 'REFERENCE_REQUIRED');
    await expectError('…and so does a bank transfer', async () =>
      as(staff, `SELECT mark_refund_paid($1, 'bank')`, [ref.id]), 'REFERENCE_REQUIRED');
    ok('A refused confirmation leaves the refund due', (await refunds(cust)).find(x => x.id === ref.id).state === 'due');
    await expectError('The database refuses a completed refund without a payment record', async () =>
      db.query(`UPDATE ticket_resolutions SET status = 'completed' WHERE id = $1`, [ref.id]), 'ticket_refund_completed_needs_payment');
    await as(staff, `SELECT mark_refund_paid($1, 'upi', '4365DEMO771')`, [ref.id]);
    const r2 = (await refunds(cust)).find(x => x.id === ref.id);
    ok('After staff record the payment the customer sees it as refunded, with the reference',
       r2.state === 'refunded' && r2.payout_reference === '4365DEMO771' && !!r2.completed_at);
    const cash = await resolve(tk.ticket_id, 'refund', line.id);
    await as(staff, `SELECT mark_refund_paid($1, 'cash')`, [cash.id]);
    ok('A cash refund needs no transaction id', (await refunds(cust)).find(x => x.id === cash.id).state === 'refunded');

    const on = await order(other, [{ variant_id: milk.id, quantity: 1 }], { item_total: mp, grand_total: mp, payment_method: 'razorpay', payment_status: 'captured' });
    await db.query(`UPDATE orders SET order_status = 'delivered' WHERE id = $1`, [on.id]);
    const tkO = await ticket(other, on.id);
    const refO = await resolve(tkO.ticket_id, 'refund', (await items(on.id))[0].id);
    await as(staff, `SELECT mark_refund_paid($1, 'simulated')`, [refO.id]);
    const tr = await refunds(other);
    ok('A Test Mode refund is never shown as refunded', tr.length === 1 && tr[0].state === 'test_recorded' && tr[0].is_real_money === false);
    ok('Customers see only the refunds on their own orders', !(await refunds(cust)).some(x => x.id === refO.id));
    await expectError('Anon cannot read refunds', async () => refunds(null), 'permission denied');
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
