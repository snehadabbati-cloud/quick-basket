-- ============================================================================
-- QUICK BASKET: Database-enforced inventory (reservations, fulfilment, history)
--
-- Every stock change happens inside this database, in one transaction, through
-- the functions below. The Flutter apps only call them and display the result.
--
--   * place_order()      reserves stock atomically while creating the order.
--                        Rows are locked, so two customers can never both buy
--                        the last unit.
--   * qb_orders_inventory_sync (trigger on orders)
--       - rider pickup / out_for_delivery / delivered  -> shelf stock reduced,
--                                                         reservation cleared
--       - cancelled before pickup / payment failed      -> reservation released
--       - cancelled after pickup                        -> NOT restocked; logged
--                                                          as awaiting return
--       - cancel undone                                  -> re-reserved, or the
--                                                          undo is refused when
--                                                          stock ran out
--   * adjust_stock()     staff-only: received, returned (after inspection),
--                        damaged/expired, count correction.
--   * inventory_movements records every change with who/what/why/which order.
--
-- Stock models (decided with the store team):
--   * 'variant' mode: each pack size is its own physical stock (milk 500 ml vs
--     1 L). Stock counted in packs on product_variants.
--   * 'shared' mode : loose produce (onions, apples). One physical pool on the
--     product, counted in base units (g / ml / pc). A 2 kg pack takes 2000 g.
--
-- Additive: reuses products, product_variants, order_items and the existing
-- inventory_movements table. No new tables.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 0. Who counts as inventory staff
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.is_inventory_staff()
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT EXISTS (
        SELECT 1 FROM public.user_roles ur
        WHERE ur.user_id = auth.uid()
          AND ur.role IN ('super_admin', 'store_manager', 'inventory_manager')
    );
$$;
REVOKE ALL ON FUNCTION public.is_inventory_staff() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_inventory_staff() TO authenticated;

-- ---------------------------------------------------------------------------
-- 1. Close role self-escalation.
--    The previous policy let any signed-in user insert ANY role for themselves
--    (including super_admin). Customers may only ever add the customer role;
--    staff roles are granted by grant_staff_role() from the SQL editor.
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS "Users can insert own roles" ON public.user_roles;
CREATE POLICY "Users can insert own roles" ON public.user_roles
    FOR INSERT TO authenticated
    WITH CHECK (auth.uid() = user_id AND role = 'customer');

-- New sign-ups without a phone (e.g. email staff accounts) all got
-- phone_number = '' which collides on the UNIQUE constraint and blocks the
-- second such sign-up. Give them a unique placeholder instead.
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS TRIGGER AS $$
BEGIN
  INSERT INTO public.profiles (id, full_name, phone_number, email)
  VALUES (
    NEW.id,
    COALESCE(NEW.raw_user_meta_data->>'full_name', 'Quick Basket Customer'),
    COALESCE(NULLIF(NEW.phone, ''), 'no-phone-' || NEW.id::text),
    NEW.email
  )
  ON CONFLICT (id) DO UPDATE
  SET phone_number = COALESCE(NULLIF(EXCLUDED.phone_number, ''), profiles.phone_number),
      updated_at = NOW();

  INSERT INTO public.user_roles (user_id, role)
  VALUES (NEW.id, 'customer')
  ON CONFLICT DO NOTHING;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

-- ---------------------------------------------------------------------------
-- 2. Columns
-- ---------------------------------------------------------------------------
ALTER TABLE public.products
    ADD COLUMN IF NOT EXISTS inventory_mode TEXT NOT NULL DEFAULT 'variant',
    ADD COLUMN IF NOT EXISTS stock_base_unit TEXT,
    ADD COLUMN IF NOT EXISTS shared_stock INT NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS shared_reserved INT NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS shared_reorder_level INT NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS rating NUMERIC(2, 1) DEFAULT 4.5,
    ADD COLUMN IF NOT EXISTS review_count INT NOT NULL DEFAULT 0;

ALTER TABLE public.products DROP CONSTRAINT IF EXISTS products_inventory_mode_check;
ALTER TABLE public.products ADD CONSTRAINT products_inventory_mode_check
    CHECK (inventory_mode IN ('variant', 'shared'));
ALTER TABLE public.products DROP CONSTRAINT IF EXISTS products_stock_base_unit_check;
ALTER TABLE public.products ADD CONSTRAINT products_stock_base_unit_check
    CHECK (stock_base_unit IS NULL OR stock_base_unit IN ('g', 'ml', 'pc'));
ALTER TABLE public.products DROP CONSTRAINT IF EXISTS products_shared_stock_check;
ALTER TABLE public.products ADD CONSTRAINT products_shared_stock_check
    CHECK (shared_stock >= 0 AND shared_reserved >= 0 AND shared_reserved <= shared_stock);
ALTER TABLE public.products DROP CONSTRAINT IF EXISTS products_shared_mode_unit_check;
ALTER TABLE public.products ADD CONSTRAINT products_shared_mode_unit_check
    CHECK (inventory_mode = 'variant' OR stock_base_unit IS NOT NULL);

ALTER TABLE public.product_variants
    ADD COLUMN IF NOT EXISTS reserved_quantity INT NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS pack_size INT NOT NULL DEFAULT 1,
    ADD COLUMN IF NOT EXISTS base_unit TEXT NOT NULL DEFAULT 'pc',
    ADD COLUMN IF NOT EXISTS reorder_level INT NOT NULL DEFAULT 15;

ALTER TABLE public.product_variants DROP CONSTRAINT IF EXISTS product_variants_reserved_check;
ALTER TABLE public.product_variants ADD CONSTRAINT product_variants_reserved_check
    CHECK (reserved_quantity >= 0 AND reserved_quantity <= stock_quantity);
ALTER TABLE public.product_variants DROP CONSTRAINT IF EXISTS product_variants_pack_size_check;
ALTER TABLE public.product_variants ADD CONSTRAINT product_variants_pack_size_check
    CHECK (pack_size > 0);
ALTER TABLE public.product_variants DROP CONSTRAINT IF EXISTS product_variants_base_unit_check;
ALTER TABLE public.product_variants ADD CONSTRAINT product_variants_base_unit_check
    CHECK (base_unit IN ('g', 'ml', 'pc'));
ALTER TABLE public.product_variants DROP CONSTRAINT IF EXISTS product_variants_reorder_level_check;
ALTER TABLE public.product_variants ADD CONSTRAINT product_variants_reorder_level_check
    CHECK (reorder_level >= 0);

-- Per order line: what the stock engine has done for it. This is what makes
-- every transition happen exactly once (no double deduction / restoration).
ALTER TABLE public.order_items
    ADD COLUMN IF NOT EXISTS product_id UUID REFERENCES public.products(id) ON DELETE SET NULL,
    ADD COLUMN IF NOT EXISTS stock_status TEXT NOT NULL DEFAULT 'none',
    ADD COLUMN IF NOT EXISTS base_quantity INT,
    ADD COLUMN IF NOT EXISTS returned_quantity INT NOT NULL DEFAULT 0;

ALTER TABLE public.order_items DROP CONSTRAINT IF EXISTS order_items_stock_status_check;
ALTER TABLE public.order_items ADD CONSTRAINT order_items_stock_status_check
    CHECK (stock_status IN ('none', 'reserved', 'fulfilled', 'released'));
ALTER TABLE public.order_items DROP CONSTRAINT IF EXISTS order_items_returned_check;
ALTER TABLE public.order_items ADD CONSTRAINT order_items_returned_check
    CHECK (returned_quantity >= 0 AND returned_quantity <= quantity);

-- Stock history: extend the existing table.
ALTER TABLE public.inventory_movements
    ALTER COLUMN variant_id DROP NOT NULL,
    ADD COLUMN IF NOT EXISTS product_id UUID REFERENCES public.products(id) ON DELETE CASCADE,
    ADD COLUMN IF NOT EXISTS movement_type TEXT,
    ADD COLUMN IF NOT EXISTS quantity INT,
    ADD COLUMN IF NOT EXISTS unit TEXT,
    ADD COLUMN IF NOT EXISTS base_quantity INT,
    ADD COLUMN IF NOT EXISTS base_unit TEXT,
    ADD COLUMN IF NOT EXISTS reserved_before INT,
    ADD COLUMN IF NOT EXISTS reserved_after INT,
    ADD COLUMN IF NOT EXISTS order_id UUID REFERENCES public.orders(id) ON DELETE SET NULL,
    ADD COLUMN IF NOT EXISTS order_item_id UUID REFERENCES public.order_items(id) ON DELETE SET NULL,
    ADD COLUMN IF NOT EXISTS note TEXT,
    ADD COLUMN IF NOT EXISTS actor_label TEXT;

ALTER TABLE public.inventory_movements DROP CONSTRAINT IF EXISTS inventory_movements_target_check;
ALTER TABLE public.inventory_movements ADD CONSTRAINT inventory_movements_target_check
    CHECK (variant_id IS NOT NULL OR product_id IS NOT NULL);

CREATE INDEX IF NOT EXISTS idx_inventory_movements_variant ON public.inventory_movements (variant_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_inventory_movements_product ON public.inventory_movements (product_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_inventory_movements_order ON public.inventory_movements (order_id);
CREATE INDEX IF NOT EXISTS idx_order_items_order ON public.order_items (order_id);

-- ---------------------------------------------------------------------------
-- 3. Guard: stock columns can only be written by the inventory functions.
--    They set a transaction-local flag; anything else (a client UPDATE, a
--    stray script) is rejected, even for staff.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.qb_guard_stock_columns()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
    IF COALESCE(current_setting('qb.inventory_write', true), '') = 'on' THEN
        RETURN NEW;
    END IF;

    IF TG_TABLE_NAME = 'product_variants' THEN
        IF TG_OP = 'INSERT' THEN
            IF NEW.stock_quantity <> 0 OR NEW.reserved_quantity <> 0 THEN
                RAISE EXCEPTION 'STOCK_WRITE_FORBIDDEN'
                    USING DETAIL = 'New variants start at 0. Add opening stock with adjust_stock().';
            END IF;
        ELSIF NEW.stock_quantity IS DISTINCT FROM OLD.stock_quantity
           OR NEW.reserved_quantity IS DISTINCT FROM OLD.reserved_quantity
           OR NEW.pack_size IS DISTINCT FROM OLD.pack_size
           OR NEW.base_unit IS DISTINCT FROM OLD.base_unit THEN
            RAISE EXCEPTION 'STOCK_WRITE_FORBIDDEN'
                USING DETAIL = 'Stock can only change through place_order(), order status changes or adjust_stock().';
        END IF;
    ELSE
        IF TG_OP = 'INSERT' THEN
            IF NEW.shared_stock <> 0 OR NEW.shared_reserved <> 0 THEN
                RAISE EXCEPTION 'STOCK_WRITE_FORBIDDEN'
                    USING DETAIL = 'New products start at 0. Add opening stock with adjust_stock().';
            END IF;
        ELSIF NEW.shared_stock IS DISTINCT FROM OLD.shared_stock
           OR NEW.shared_reserved IS DISTINCT FROM OLD.shared_reserved
           OR NEW.inventory_mode IS DISTINCT FROM OLD.inventory_mode
           OR NEW.stock_base_unit IS DISTINCT FROM OLD.stock_base_unit THEN
            RAISE EXCEPTION 'STOCK_WRITE_FORBIDDEN'
                USING DETAIL = 'Stock can only change through place_order(), order status changes or adjust_stock().';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS qb_guard_variant_stock ON public.product_variants;
CREATE TRIGGER qb_guard_variant_stock
    BEFORE INSERT OR UPDATE ON public.product_variants
    FOR EACH ROW EXECUTE FUNCTION public.qb_guard_stock_columns();

DROP TRIGGER IF EXISTS qb_guard_product_stock ON public.products;
CREATE TRIGGER qb_guard_product_stock
    BEFORE INSERT OR UPDATE ON public.products
    FOR EACH ROW EXECUTE FUNCTION public.qb_guard_stock_columns();

-- ---------------------------------------------------------------------------
-- 4. Internal helpers (not callable by clients)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.qb_actor_label()
RETURNS TEXT
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT CASE
        WHEN auth.uid() IS NULL THEN 'System'
        WHEN public.is_inventory_staff() THEN COALESCE(
            (SELECT NULLIF(p.full_name, 'Quick Basket Customer') FROM public.profiles p WHERE p.id = auth.uid()),
            (SELECT p.email FROM public.profiles p WHERE p.id = auth.uid()),
            'Staff')
        ELSE 'Customer'
    END;
$$;

CREATE OR REPLACE FUNCTION public.qb_log_movement(
    p_variant_id UUID,
    p_product_id UUID,
    p_type TEXT,
    p_quantity INT,
    p_unit TEXT,
    p_base_quantity INT,
    p_base_unit TEXT,
    p_shelf_before INT,
    p_shelf_after INT,
    p_reserved_before INT,
    p_reserved_after INT,
    p_order_id UUID,
    p_order_item_id UUID,
    p_note TEXT
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    INSERT INTO public.inventory_movements (
        variant_id, product_id, store_id, movement_type, reason,
        quantity, unit, base_quantity, base_unit,
        previous_quantity, quantity_changed, new_quantity,
        reserved_before, reserved_after,
        order_id, order_item_id, note,
        updated_by, actor_label
    ) VALUES (
        p_variant_id, p_product_id,
        COALESCE((SELECT o.store_id FROM public.orders o WHERE o.id = p_order_id),
                 (SELECT s.id FROM public.stores s ORDER BY s.created_at LIMIT 1)),
        p_type, p_type,
        p_quantity, p_unit, p_base_quantity, p_base_unit,
        p_shelf_before, p_shelf_after - p_shelf_before, p_shelf_after,
        p_reserved_before, p_reserved_after,
        p_order_id, p_order_item_id, p_note,
        (SELECT pr.id FROM public.profiles pr WHERE pr.id = auth.uid()),
        public.qb_actor_label()
    );
END;
$$;

-- Apply one stock transition to one order line. Callers hold the order line
-- lock; the stock row is locked by the UPDATE itself. Returns FALSE (instead
-- of raising) when a reservation does not fit, so callers can report every
-- short item at once.
CREATE OR REPLACE FUNCTION public.qb_apply_item_transition(p_item_id UUID, p_action TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    it RECORD;
    v RECORD;
    p RECORD;
    v_shared BOOLEAN;
    v_base INT;
    v_shelf_before INT; v_shelf_after INT;
    v_res_before INT;   v_res_after INT;
    v_unit TEXT; v_qty INT; v_type TEXT;
BEGIN
    PERFORM set_config('qb.inventory_write', 'on', true);

    SELECT * INTO it FROM public.order_items WHERE id = p_item_id;
    SELECT * INTO v FROM public.product_variants WHERE id = it.variant_id;
    SELECT * INTO p FROM public.products WHERE id = v.product_id;
    v_shared := p.inventory_mode = 'shared';
    v_base := COALESCE(it.base_quantity, it.quantity * v.pack_size);

    IF p_action = 'reserve' THEN
        IF it.stock_status NOT IN ('none', 'released') THEN RETURN TRUE; END IF;
        IF v_shared THEN
            UPDATE public.products SET shared_reserved = shared_reserved + v_base, updated_at = NOW()
             WHERE id = p.id AND shared_stock - shared_reserved >= v_base
            RETURNING shared_stock, shared_reserved - v_base, shared_reserved
                 INTO v_shelf_before, v_res_before, v_res_after;
        ELSE
            UPDATE public.product_variants SET reserved_quantity = reserved_quantity + it.quantity, updated_at = NOW()
             WHERE id = v.id AND stock_quantity - reserved_quantity >= it.quantity
            RETURNING stock_quantity, reserved_quantity - it.quantity, reserved_quantity
                 INTO v_shelf_before, v_res_before, v_res_after;
        END IF;
        IF NOT FOUND THEN RETURN FALSE; END IF;
        v_shelf_after := v_shelf_before;
        UPDATE public.order_items SET stock_status = 'reserved' WHERE id = it.id;
        v_type := CASE WHEN it.stock_status = 'released' THEN 're_reserved' ELSE 'reserved' END;

    ELSIF p_action = 'release' THEN
        IF it.stock_status <> 'reserved' THEN RETURN TRUE; END IF;
        IF v_shared THEN
            UPDATE public.products SET shared_reserved = shared_reserved - v_base, updated_at = NOW()
             WHERE id = p.id
            RETURNING shared_stock, shared_reserved + v_base, shared_reserved
                 INTO v_shelf_before, v_res_before, v_res_after;
        ELSE
            UPDATE public.product_variants SET reserved_quantity = reserved_quantity - it.quantity, updated_at = NOW()
             WHERE id = v.id
            RETURNING stock_quantity, reserved_quantity + it.quantity, reserved_quantity
                 INTO v_shelf_before, v_res_before, v_res_after;
        END IF;
        v_shelf_after := v_shelf_before;
        UPDATE public.order_items SET stock_status = 'released' WHERE id = it.id;
        v_type := 'released';

    ELSIF p_action = 'fulfil' THEN
        IF it.stock_status <> 'reserved' THEN RETURN TRUE; END IF;
        IF v_shared THEN
            UPDATE public.products
               SET shared_stock = shared_stock - v_base, shared_reserved = shared_reserved - v_base, updated_at = NOW()
             WHERE id = p.id
            RETURNING shared_stock + v_base, shared_stock, shared_reserved + v_base, shared_reserved
                 INTO v_shelf_before, v_shelf_after, v_res_before, v_res_after;
        ELSE
            UPDATE public.product_variants
               SET stock_quantity = stock_quantity - it.quantity, reserved_quantity = reserved_quantity - it.quantity, updated_at = NOW()
             WHERE id = v.id
            RETURNING stock_quantity + it.quantity, stock_quantity, reserved_quantity + it.quantity, reserved_quantity
                 INTO v_shelf_before, v_shelf_after, v_res_before, v_res_after;
        END IF;
        UPDATE public.order_items SET stock_status = 'fulfilled' WHERE id = it.id;
        v_type := 'fulfilled';
    ELSE
        RAISE EXCEPTION 'Unknown stock action %', p_action;
    END IF;

    IF v_shared THEN v_unit := p.stock_base_unit; v_qty := v_base;
    ELSE v_unit := 'pack'; v_qty := it.quantity; END IF;

    PERFORM public.qb_log_movement(
        v.id, p.id, v_type, v_qty, v_unit, v_base, COALESCE(p.stock_base_unit, v.base_unit),
        v_shelf_before, v_shelf_after, v_res_before, v_res_after,
        it.order_id, it.id, NULL);
    RETURN TRUE;
END;
$$;

REVOKE ALL ON FUNCTION public.qb_actor_label() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.qb_log_movement(UUID, UUID, TEXT, INT, TEXT, INT, TEXT, INT, INT, INT, INT, UUID, UUID, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.qb_apply_item_transition(UUID, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.qb_guard_stock_columns() FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 5. place_order: create the order and reserve its stock in ONE transaction.
--
--    p_order: { order_number, address_id, item_total, discount_amount,
--               delivery_fee, taxes, grand_total, payment_method,
--               payment_status, delivery_otp, delivery_instructions, user_id }
--    p_items: [ { variant_id | sku, quantity } ]
--
--    Prices, product names and units come from the database, not the client.
--    Short stock raises INSUFFICIENT_STOCK with a JSON detail listing every
--    short line; nothing is written in that case.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.place_order(p_order JSONB, p_items JSONB)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_uid UUID := auth.uid();
    v_user UUID;
    v_order public.orders%ROWTYPE;
    v_store UUID;
    v_lines JSONB := '[]'::JSONB;
    v_short JSONB := '[]'::JSONB;
    v_server_total NUMERIC(10, 2) := 0;
    v_payment_status TEXT;
    r RECORD;
    v_item_id UUID;
BEGIN
    IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
        RAISE EXCEPTION 'EMPTY_ORDER' USING DETAIL = 'An order needs at least one item.';
    END IF;

    -- Resolve each line to a real, active variant (by id, else by SKU) and
    -- merge duplicate lines of the same variant.
    FOR r IN
        WITH raw AS (
            SELECT e->>'variant_id' AS vid, NULLIF(UPPER(e->>'sku'), '') AS sku,
                   (e->>'quantity')::INT AS qty
            FROM jsonb_array_elements(p_items) e
        ), resolved AS (
            SELECT COALESCE(
                       (SELECT pv.id FROM public.product_variants pv
                         WHERE pv.id = CASE WHEN raw.vid ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
                                            THEN raw.vid::UUID END),
                       (SELECT pv.id FROM public.product_variants pv
                         WHERE UPPER(pv.sku) = COALESCE(raw.sku, UPPER(raw.vid)))
                   ) AS variant_id,
                   COALESCE(raw.sku, raw.vid) AS requested,
                   raw.qty
            FROM raw
        )
        SELECT variant_id, MIN(requested) AS requested, SUM(qty)::INT AS qty
        FROM resolved GROUP BY variant_id
    LOOP
        IF r.variant_id IS NULL THEN
            RAISE EXCEPTION 'UNKNOWN_PRODUCT' USING DETAIL = jsonb_build_object('requested', r.requested)::TEXT;
        END IF;
        IF r.qty IS NULL OR r.qty < 1 OR r.qty > 100 THEN
            RAISE EXCEPTION 'INVALID_QUANTITY' USING DETAIL = jsonb_build_object('variant_id', r.variant_id, 'quantity', r.qty)::TEXT;
        END IF;
        v_lines := v_lines || jsonb_build_object('variant_id', r.variant_id, 'qty', r.qty);
    END LOOP;

    -- Lock every stock row this order touches, always in id order so two
    -- multi-item orders can never deadlock each other.
    PERFORM 1 FROM public.products p
     WHERE p.inventory_mode = 'shared'
       AND p.id IN (SELECT pv.product_id FROM public.product_variants pv
                     WHERE pv.id IN (SELECT (l->>'variant_id')::UUID FROM jsonb_array_elements(v_lines) l))
     ORDER BY p.id FOR UPDATE;
    PERFORM 1 FROM public.product_variants pv
     WHERE pv.id IN (SELECT (l->>'variant_id')::UUID FROM jsonb_array_elements(v_lines) l)
     ORDER BY pv.id FOR UPDATE;

    -- With the rows locked, check availability for every line.
    FOR r IN
        SELECT pv.id AS variant_id, pv.sku, pv.unit, pv.pack_size, pv.selling_price,
               pv.is_active AS v_active, p.is_active AS p_active, p.id AS product_id, p.name,
               p.inventory_mode,
               CASE WHEN p.inventory_mode = 'shared'
                    THEN (p.shared_stock - p.shared_reserved) / pv.pack_size
                    ELSE pv.stock_quantity - pv.reserved_quantity END AS available,
               (l->>'qty')::INT AS qty
        FROM jsonb_array_elements(v_lines) l
        JOIN public.product_variants pv ON pv.id = (l->>'variant_id')::UUID
        JOIN public.products p ON p.id = pv.product_id
        ORDER BY p.id, pv.id
    LOOP
        IF NOT (COALESCE(r.v_active, false) AND COALESCE(r.p_active, false)) OR r.available < r.qty THEN
            v_short := v_short || jsonb_build_object(
                'variant_id', r.variant_id, 'sku', r.sku, 'name', r.name, 'unit', r.unit,
                'requested', r.qty,
                'available', CASE WHEN COALESCE(r.v_active, false) AND COALESCE(r.p_active, false)
                                  THEN GREATEST(r.available, 0) ELSE 0 END);
        END IF;
        v_server_total := v_server_total + r.selling_price * r.qty;
    END LOOP;

    IF jsonb_array_length(v_short) > 0 THEN
        RAISE EXCEPTION 'INSUFFICIENT_STOCK' USING DETAIL = v_short::TEXT;
    END IF;

    IF p_order ? 'item_total' AND ABS((p_order->>'item_total')::NUMERIC - v_server_total) > 0.01 THEN
        RAISE EXCEPTION 'PRICE_CHANGED'
            USING DETAIL = jsonb_build_object('expected_item_total', v_server_total)::TEXT;
    END IF;

    -- Who placed it: the signed-in user; otherwise a known profile id passed
    -- by the app (guest / legacy flows); otherwise no user.
    IF v_uid IS NOT NULL THEN
        v_user := v_uid;
    ELSIF COALESCE(p_order->>'user_id', '') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
        SELECT pr.id INTO v_user FROM public.profiles pr WHERE pr.id = (p_order->>'user_id')::UUID;
    END IF;

    SELECT s.id INTO v_store FROM public.stores s WHERE s.is_active ORDER BY s.created_at LIMIT 1;
    IF v_store IS NULL THEN
        RAISE EXCEPTION 'NO_ACTIVE_STORE';
    END IF;

    v_payment_status := CASE WHEN p_order->>'payment_status' IN ('pending', 'captured')
                             THEN p_order->>'payment_status' ELSE 'pending' END;

    INSERT INTO public.orders (
        order_number, user_id, store_id, address_id,
        item_total, discount_amount, delivery_fee, taxes, grand_total,
        payment_method, payment_status, order_status, delivery_otp,
        delivery_instructions, refund_status
    ) VALUES (
        COALESCE(NULLIF(p_order->>'order_number', ''), 'QB-' || to_char(clock_timestamp(), 'YYMMDDHH24MISSMS')),
        v_user,
        v_store,
        CASE WHEN COALESCE(p_order->>'address_id', '') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
             THEN (SELECT a.id FROM public.user_addresses a WHERE a.id = (p_order->>'address_id')::UUID) END,
        v_server_total,
        COALESCE((p_order->>'discount_amount')::NUMERIC, 0),
        COALESCE((p_order->>'delivery_fee')::NUMERIC, 0),
        COALESCE((p_order->>'taxes')::NUMERIC, 0),
        COALESCE((p_order->>'grand_total')::NUMERIC, v_server_total),
        COALESCE(NULLIF(p_order->>'payment_method', ''), 'cod'),
        v_payment_status::payment_status,
        'placed',
        COALESCE(NULLIF(p_order->>'delivery_otp', ''), lpad((floor(random() * 9000) + 1000)::INT::TEXT, 4, '0')),
        p_order->>'delivery_instructions',
        'none'
    ) RETURNING * INTO v_order;

    FOR r IN
        SELECT pv.id AS variant_id, pv.product_id, pv.unit, pv.pack_size, pv.selling_price, p.name,
               (l->>'qty')::INT AS qty
        FROM jsonb_array_elements(v_lines) l
        JOIN public.product_variants pv ON pv.id = (l->>'variant_id')::UUID
        JOIN public.products p ON p.id = pv.product_id
        ORDER BY pv.product_id, pv.id
    LOOP
        INSERT INTO public.order_items (
            order_id, variant_id, product_id, product_name, variant_unit,
            unit_price, quantity, total_price, base_quantity, stock_status
        ) VALUES (
            v_order.id, r.variant_id, r.product_id, r.name, r.unit,
            r.selling_price, r.qty, r.selling_price * r.qty, r.qty * r.pack_size, 'none'
        ) RETURNING id INTO v_item_id;

        IF NOT public.qb_apply_item_transition(v_item_id, 'reserve') THEN
            -- Cannot happen while the rows are locked, but never oversell.
            RAISE EXCEPTION 'INSUFFICIENT_STOCK'
                USING DETAIL = jsonb_build_array(jsonb_build_object('variant_id', r.variant_id, 'name', r.name))::TEXT;
        END IF;
    END LOOP;

    RETURN to_jsonb(v_order);
END;
$$;

REVOKE ALL ON FUNCTION public.place_order(JSONB, JSONB) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.place_order(JSONB, JSONB) TO anon, authenticated;

-- ---------------------------------------------------------------------------
-- 6. Order lifecycle -> stock (runs for every status change, from any app)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.qb_orders_inventory_sync()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    it RECORD;
    v_short JSONB := '[]'::JSONB;
    v_left_store BOOLEAN;
    v_shelf INT; v_reserved INT; v_qty INT;
    v_unit TEXT; v_base_unit TEXT;
BEGIN
    v_left_store := NEW.order_status::TEXT IN ('out_for_delivery', 'delivered')
                    OR (NEW.picked_up_at IS NOT NULL AND OLD.picked_up_at IS NULL);

    IF NEW.order_status::TEXT = 'cancelled' AND OLD.order_status::TEXT IS DISTINCT FROM 'cancelled' THEN
        -- Before pickup: give the reservation back. After pickup: the goods are
        -- with the rider; they return to sale only via adjust_stock('returned').
        FOR it IN SELECT * FROM public.order_items WHERE order_id = NEW.id
                  ORDER BY product_id, variant_id FOR UPDATE
        LOOP
            IF it.stock_status = 'reserved' THEN
                PERFORM public.qb_apply_item_transition(it.id, 'release');
            ELSIF it.stock_status = 'fulfilled' AND it.returned_quantity < it.quantity THEN
                -- Nothing moves; record the current levels so the history reads
                -- correctly and the ledger still balances.
                SELECT CASE WHEN p.inventory_mode = 'shared' THEN p.shared_stock ELSE pv.stock_quantity END,
                       CASE WHEN p.inventory_mode = 'shared' THEN p.shared_reserved ELSE pv.reserved_quantity END,
                       CASE WHEN p.inventory_mode = 'shared' THEN p.stock_base_unit ELSE 'pack' END,
                       COALESCE(p.stock_base_unit, pv.base_unit),
                       CASE WHEN p.inventory_mode = 'shared' THEN (it.quantity - it.returned_quantity) * pv.pack_size
                            ELSE it.quantity - it.returned_quantity END
                  INTO v_shelf, v_reserved, v_unit, v_base_unit, v_qty
                  FROM public.product_variants pv JOIN public.products p ON p.id = pv.product_id
                 WHERE pv.id = it.variant_id;
                PERFORM public.qb_log_movement(
                    it.variant_id, it.product_id, 'awaiting_return', v_qty, v_unit,
                    (it.quantity - it.returned_quantity) * (SELECT pack_size FROM public.product_variants WHERE id = it.variant_id),
                    v_base_unit, v_shelf, v_shelf, v_reserved, v_reserved, NEW.id, it.id,
                    'Order cancelled after pickup. Restock only after the item is returned and inspected.');
            END IF;
        END LOOP;

    ELSIF OLD.order_status::TEXT = 'cancelled' AND NEW.order_status::TEXT <> 'cancelled' THEN
        -- Cancel undone: take the stock back, or refuse the undo.
        FOR it IN SELECT oi.*, p.name AS pname FROM public.order_items oi
                  LEFT JOIN public.products p ON p.id = oi.product_id
                  WHERE oi.order_id = NEW.id
                  ORDER BY oi.product_id, oi.variant_id FOR UPDATE OF oi
        LOOP
            IF it.stock_status = 'released' THEN
                IF NOT public.qb_apply_item_transition(it.id, 'reserve') THEN
                    v_short := v_short || jsonb_build_object('variant_id', it.variant_id, 'name', it.pname,
                                                             'requested', it.quantity);
                END IF;
            END IF;
        END LOOP;
        IF jsonb_array_length(v_short) > 0 THEN
            RAISE EXCEPTION 'INSUFFICIENT_STOCK' USING DETAIL = v_short::TEXT,
                HINT = 'Not enough stock left to restore this order.';
        END IF;
        IF v_left_store THEN
            FOR it IN SELECT id FROM public.order_items WHERE order_id = NEW.id AND stock_status = 'reserved'
                      ORDER BY product_id, variant_id
            LOOP
                PERFORM public.qb_apply_item_transition(it.id, 'fulfil');
            END LOOP;
        END IF;

    ELSIF NEW.order_status::TEXT <> 'cancelled' AND v_left_store THEN
        FOR it IN SELECT id FROM public.order_items WHERE order_id = NEW.id AND stock_status = 'reserved'
                  ORDER BY product_id, variant_id FOR UPDATE
        LOOP
            PERFORM public.qb_apply_item_transition(it.id, 'fulfil');
        END LOOP;
    END IF;

    -- Online payment failed: nothing was paid, release whatever is still held.
    IF NEW.payment_status::TEXT = 'failed' AND OLD.payment_status::TEXT IS DISTINCT FROM 'failed' THEN
        FOR it IN SELECT id FROM public.order_items WHERE order_id = NEW.id AND stock_status = 'reserved'
                  ORDER BY product_id, variant_id FOR UPDATE
        LOOP
            PERFORM public.qb_apply_item_transition(it.id, 'release');
        END LOOP;
    END IF;

    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.qb_orders_inventory_sync() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS qb_orders_inventory_sync ON public.orders;
CREATE TRIGGER qb_orders_inventory_sync
    AFTER UPDATE OF order_status, payment_status, picked_up_at ON public.orders
    FOR EACH ROW
    WHEN (OLD.order_status IS DISTINCT FROM NEW.order_status
       OR OLD.payment_status IS DISTINCT FROM NEW.payment_status
       OR OLD.picked_up_at IS DISTINCT FROM NEW.picked_up_at)
    EXECUTE FUNCTION public.qb_orders_inventory_sync();

-- ---------------------------------------------------------------------------
-- 7. adjust_stock: the only way staff change physical stock.
--
--    p_type: received | returned | damaged | correction
--    Quantity units:
--      * variant-mode product -> packs of p_variant_id
--      * shared-mode product  -> base units of the pool (g / ml / pc)
--      * with p_order_item_id (a return of a delivered/cancelled line) ->
--        packs of that order line
--    The shelf can never go below what is reserved for placed orders.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.adjust_stock(
    p_type TEXT,
    p_quantity INT,
    p_variant_id UUID DEFAULT NULL,
    p_product_id UUID DEFAULT NULL,
    p_note TEXT DEFAULT NULL,
    p_order_item_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_variant_id UUID := p_variant_id;
    v_product_id UUID := p_product_id;
    v_item_order UUID;
    v_item_qty INT;
    v_item_returned INT;
    v_item_status TEXT;
    v_pack_size INT;
    v_variant_base_unit TEXT;
    v_mode TEXT;
    v_pool_unit TEXT;
    v_shared BOOLEAN;
    v_qty INT;           -- in the target's own unit (packs or base units)
    v_shelf_before INT; v_shelf_after INT; v_reserved INT;
    v_unit TEXT; v_base_unit TEXT;
BEGIN
    IF NOT public.is_inventory_staff() THEN
        RAISE EXCEPTION 'NOT_AUTHORISED' USING DETAIL = 'Only inventory staff can adjust stock.';
    END IF;
    IF p_type IS NULL OR p_type NOT IN ('received', 'returned', 'damaged', 'correction') THEN
        RAISE EXCEPTION 'INVALID_ADJUSTMENT' USING DETAIL = 'Type must be received, returned, damaged or correction.';
    END IF;
    IF p_quantity IS NULL OR p_quantity < 0 OR (p_type <> 'correction' AND p_quantity = 0) THEN
        RAISE EXCEPTION 'INVALID_QUANTITY';
    END IF;
    PERFORM set_config('qb.inventory_write', 'on', true);

    IF p_order_item_id IS NOT NULL THEN
        IF p_type <> 'returned' THEN
            RAISE EXCEPTION 'INVALID_ADJUSTMENT' USING DETAIL = 'An order line can only be used with returned.';
        END IF;
        SELECT oi.variant_id, oi.order_id, oi.quantity, oi.returned_quantity, oi.stock_status
          INTO v_variant_id, v_item_order, v_item_qty, v_item_returned, v_item_status
          FROM public.order_items oi WHERE oi.id = p_order_item_id FOR UPDATE;
        IF NOT FOUND THEN RAISE EXCEPTION 'UNKNOWN_ORDER_ITEM'; END IF;
        IF v_item_status <> 'fulfilled' THEN
            RAISE EXCEPTION 'NOT_RETURNABLE' USING DETAIL = 'Only items that left the store can be returned.';
        END IF;
        IF v_item_returned + p_quantity > v_item_qty THEN
            RAISE EXCEPTION 'NOT_RETURNABLE'
                USING DETAIL = format('Only %s of %s can still be returned.', v_item_qty - v_item_returned, v_item_qty);
        END IF;
    END IF;

    IF v_variant_id IS NOT NULL THEN
        SELECT pv.product_id, pv.pack_size, pv.base_unit
          INTO v_product_id, v_pack_size, v_variant_base_unit
          FROM public.product_variants pv WHERE pv.id = v_variant_id;
        IF NOT FOUND THEN RAISE EXCEPTION 'UNKNOWN_PRODUCT'; END IF;
    END IF;

    SELECT p.inventory_mode, p.stock_base_unit INTO v_mode, v_pool_unit
      FROM public.products p WHERE p.id = v_product_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'UNKNOWN_PRODUCT'; END IF;
    v_shared := v_mode = 'shared';

    IF NOT v_shared AND v_variant_id IS NULL THEN
        RAISE EXCEPTION 'VARIANT_REQUIRED' USING DETAIL = 'This product keeps stock per pack size; pass p_variant_id.';
    END IF;

    -- A returned order line is counted in its packs; a pool counts base units.
    IF p_order_item_id IS NOT NULL AND v_shared THEN
        v_qty := p_quantity * v_pack_size;
    ELSE
        v_qty := p_quantity;
    END IF;

    IF v_shared THEN
        SELECT shared_stock, shared_reserved INTO v_shelf_before, v_reserved
          FROM public.products WHERE id = v_product_id;
        v_unit := v_pool_unit; v_base_unit := v_pool_unit;
    ELSE
        SELECT stock_quantity, reserved_quantity INTO v_shelf_before, v_reserved
          FROM public.product_variants WHERE id = v_variant_id FOR UPDATE;
        v_unit := 'pack'; v_base_unit := v_variant_base_unit;
    END IF;

    v_shelf_after := CASE p_type
        WHEN 'received' THEN v_shelf_before + v_qty
        WHEN 'returned' THEN v_shelf_before + v_qty
        WHEN 'damaged' THEN v_shelf_before - v_qty
        ELSE v_qty END;

    IF v_shelf_after < v_reserved THEN
        RAISE EXCEPTION 'BELOW_RESERVED'
            USING DETAIL = jsonb_build_object('reserved', v_reserved, 'unit', v_unit, 'requested_shelf', v_shelf_after)::TEXT;
    END IF;
    IF v_shelf_after = v_shelf_before THEN
        RAISE EXCEPTION 'NO_CHANGE';
    END IF;

    IF v_shared THEN
        UPDATE public.products SET shared_stock = v_shelf_after, updated_at = NOW() WHERE id = v_product_id;
    ELSE
        UPDATE public.product_variants SET stock_quantity = v_shelf_after, updated_at = NOW() WHERE id = v_variant_id;
    END IF;

    IF p_order_item_id IS NOT NULL THEN
        UPDATE public.order_items SET returned_quantity = returned_quantity + p_quantity WHERE id = p_order_item_id;
    END IF;

    PERFORM public.qb_log_movement(
        v_variant_id, v_product_id, p_type, ABS(v_shelf_after - v_shelf_before), v_unit,
        ABS(v_shelf_after - v_shelf_before) * CASE WHEN v_shared THEN 1 ELSE v_pack_size END, v_base_unit,
        v_shelf_before, v_shelf_after, v_reserved, v_reserved,
        v_item_order, p_order_item_id,
        NULLIF(TRIM(COALESCE(p_note, '')), ''));

    RETURN jsonb_build_object(
        'product_id', v_product_id, 'variant_id', v_variant_id, 'mode', v_mode,
        'unit', v_unit, 'on_shelf', v_shelf_after, 'reserved', v_reserved,
        'available', v_shelf_after - v_reserved);
END;
$$;
REVOKE ALL ON FUNCTION public.adjust_stock(TEXT, INT, UUID, UUID, TEXT, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.adjust_stock(TEXT, INT, UUID, UUID, TEXT, UUID) TO authenticated;

-- ---------------------------------------------------------------------------
-- 8. Row Level Security: remove the open stock policies
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS "Staff can update product variants" ON public.product_variants;
DROP POLICY IF EXISTS "Staff can insert product variants" ON public.product_variants;
DROP POLICY IF EXISTS "Staff can update products" ON public.products;

DROP POLICY IF EXISTS "Inventory staff can view all product variants" ON public.product_variants;
CREATE POLICY "Inventory staff can view all product variants" ON public.product_variants
    FOR SELECT TO authenticated USING (public.is_inventory_staff());
DROP POLICY IF EXISTS "Inventory staff can insert product variants" ON public.product_variants;
CREATE POLICY "Inventory staff can insert product variants" ON public.product_variants
    FOR INSERT TO authenticated WITH CHECK (public.is_inventory_staff());
DROP POLICY IF EXISTS "Inventory staff can update product variants" ON public.product_variants;
CREATE POLICY "Inventory staff can update product variants" ON public.product_variants
    FOR UPDATE TO authenticated USING (public.is_inventory_staff()) WITH CHECK (public.is_inventory_staff());

DROP POLICY IF EXISTS "Inventory staff can view all products" ON public.products;
CREATE POLICY "Inventory staff can view all products" ON public.products
    FOR SELECT TO authenticated USING (public.is_inventory_staff());
DROP POLICY IF EXISTS "Inventory staff can insert products" ON public.products;
CREATE POLICY "Inventory staff can insert products" ON public.products
    FOR INSERT TO authenticated WITH CHECK (public.is_inventory_staff());
DROP POLICY IF EXISTS "Inventory staff can update products" ON public.products;
CREATE POLICY "Inventory staff can update products" ON public.products
    FOR UPDATE TO authenticated USING (public.is_inventory_staff()) WITH CHECK (public.is_inventory_staff());

-- Stock history: staff read; nobody writes directly (functions only).
DROP POLICY IF EXISTS "Inventory staff can view stock history" ON public.inventory_movements;
CREATE POLICY "Inventory staff can view stock history" ON public.inventory_movements
    FOR SELECT TO authenticated USING (public.is_inventory_staff());

-- Brands: staff may add a brand when creating a product.
DROP POLICY IF EXISTS "Inventory staff can insert brands" ON public.brands;
CREATE POLICY "Inventory staff can insert brands" ON public.brands
    FOR INSERT TO authenticated WITH CHECK (public.is_inventory_staff());

-- ---------------------------------------------------------------------------
-- 9. Realtime: every open Customer / Admin screen hears stock changes.
-- ---------------------------------------------------------------------------
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime') THEN
        IF NOT EXISTS (SELECT 1 FROM pg_publication_tables
                       WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'product_variants') THEN
            ALTER PUBLICATION supabase_realtime ADD TABLE public.product_variants;
        END IF;
        IF NOT EXISTS (SELECT 1 FROM pg_publication_tables
                       WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'products') THEN
            ALTER PUBLICATION supabase_realtime ADD TABLE public.products;
        END IF;
    END IF;
END $$;

-- ---------------------------------------------------------------------------
-- 10. Staff provisioning (run from the SQL editor only; never from the app)
--
--     1. Dashboard > Authentication > Users > Add user (email + password,
--        "Auto confirm user" on).
--     2. SELECT public.grant_staff_role('manager@quickbasket.com', 'store_manager');
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.grant_staff_role(p_email TEXT, p_role app_role, p_full_name TEXT DEFAULT NULL)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
    v_user auth.users%ROWTYPE;
BEGIN
    IF p_role = 'customer' THEN
        RAISE EXCEPTION 'Use a staff role, e.g. store_manager or inventory_manager.';
    END IF;
    SELECT * INTO v_user FROM auth.users WHERE LOWER(email) = LOWER(TRIM(p_email)) LIMIT 1;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'No Auth user with email %. Create it first in Authentication > Users.', p_email;
    END IF;

    INSERT INTO public.profiles (id, full_name, phone_number, email)
    VALUES (v_user.id, COALESCE(p_full_name, 'Store Manager'),
            COALESCE(NULLIF(v_user.phone, ''), 'no-phone-' || v_user.id::TEXT), v_user.email)
    ON CONFLICT (id) DO UPDATE
       SET full_name = COALESCE(p_full_name, NULLIF(profiles.full_name, 'Quick Basket Customer'), 'Store Manager'),
           email = EXCLUDED.email, updated_at = NOW();

    INSERT INTO public.user_roles (user_id, role) VALUES (v_user.id, p_role)
    ON CONFLICT (user_id, role) DO NOTHING;

    RETURN format('%s now has role %s', v_user.email, p_role);
END;
$$;
REVOKE ALL ON FUNCTION public.grant_staff_role(TEXT, app_role, TEXT) FROM PUBLIC, anon, authenticated;
