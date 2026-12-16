-- ============================================================================
-- QUICK BASKET: Ticket resolutions - replacement and refund
--
-- From a customer's support ticket about a delivered order, staff can:
--
--   * REPLACEMENT: send the chosen items again as a free (Rs 0) order to the
--     same customer and address. It reserves stock and goes through the
--     normal Accept -> Pack -> Rider -> Deliver steps. When it is delivered
--     the resolution completes; if it is cancelled the items can be resolved
--     again.
--   * REFUND: the server works out the amount (the item's price minus its
--     share of the order's coupon discount), never more than the customer
--     paid. A refund starts as "due" and is completed when staff record how
--     it was paid. NO MONEY MOVES FROM THE APP: cash-on-delivery refunds are
--     real money that staff send by UPI / cash / bank themselves; orders paid
--     online were paid in Test Mode (simulated checkout), so their refunds are
--     recorded as Test Mode and are not real money.
--
-- Rules enforced here (not in the app):
--   * staff only; only customer tickets linked to a DELIVERED order;
--   * an order line is never replaced/refunded for more than was ordered,
--     across all resolutions (cancelled ones don't count);
--   * refunds on an order never exceed what was paid (excluding the tip);
--   * customers cannot create Rs 0 "replacement" orders themselves;
--   * every step is written to the ticket conversation.
--
-- Refunds are a separate record from checkout payments, tips, rider earnings
-- and payouts. Safe to run more than once.
-- ============================================================================

ALTER TABLE public.orders ADD COLUMN IF NOT EXISTS replacement_for UUID REFERENCES public.orders(id) ON DELETE SET NULL;
CREATE INDEX IF NOT EXISTS idx_orders_replacement_for ON public.orders (replacement_for) WHERE replacement_for IS NOT NULL;

CREATE TABLE IF NOT EXISTS public.ticket_resolutions (
    id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    ticket_id UUID NOT NULL REFERENCES public.support_tickets(id) ON DELETE CASCADE,
    order_id UUID NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
    kind TEXT NOT NULL CHECK (kind IN ('replacement', 'refund')),
    -- replacement: pending until the replacement order is delivered
    -- refund:      pending = refund due, completed = staff recorded the payment
    status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'completed', 'cancelled')),
    replacement_order_id UUID REFERENCES public.orders(id) ON DELETE SET NULL,
    amount_paise INT NOT NULL DEFAULT 0 CHECK (amount_paise >= 0),
    is_real_money BOOLEAN NOT NULL DEFAULT false,  -- true only for cash-on-delivery refunds
    payout_method TEXT CHECK (payout_method IN ('upi', 'cash', 'bank', 'simulated')),
    payout_reference TEXT CHECK (char_length(payout_reference) <= 100),
    note TEXT CHECK (char_length(note) <= 500),
    cancelled_reason TEXT CHECK (char_length(cancelled_reason) <= 300),
    created_by UUID,
    created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    completed_by UUID,
    completed_at TIMESTAMPTZ
);
CREATE INDEX IF NOT EXISTS idx_ticket_resolutions_ticket ON public.ticket_resolutions (ticket_id, created_at);
CREATE INDEX IF NOT EXISTS idx_ticket_resolutions_order ON public.ticket_resolutions (order_id);
CREATE INDEX IF NOT EXISTS idx_ticket_resolutions_replacement ON public.ticket_resolutions (replacement_order_id);

CREATE TABLE IF NOT EXISTS public.ticket_resolution_items (
    resolution_id UUID NOT NULL REFERENCES public.ticket_resolutions(id) ON DELETE CASCADE,
    order_item_id UUID NOT NULL REFERENCES public.order_items(id) ON DELETE CASCADE,
    quantity INT NOT NULL CHECK (quantity > 0),
    amount_paise INT NOT NULL DEFAULT 0 CHECK (amount_paise >= 0),
    PRIMARY KEY (resolution_id, order_item_id)
);
CREATE INDEX IF NOT EXISTS idx_ticket_resolution_items_item ON public.ticket_resolution_items (order_item_id);

-- Staff read; nobody writes directly (only through the functions below).
ALTER TABLE public.ticket_resolutions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ticket_resolution_items ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Staff read resolutions" ON public.ticket_resolutions;
CREATE POLICY "Staff read resolutions" ON public.ticket_resolutions
    FOR SELECT TO authenticated USING (public.is_order_staff());
DROP POLICY IF EXISTS "Staff read resolution items" ON public.ticket_resolution_items;
CREATE POLICY "Staff read resolution items" ON public.ticket_resolution_items
    FOR SELECT TO authenticated USING (public.is_order_staff());
REVOKE ALL ON public.ticket_resolutions, public.ticket_resolution_items FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.ticket_resolutions, public.ticket_resolution_items TO authenticated;

-- ---------------------------------------------------------------------------
-- Customers cannot place Rs 0 "replacement" orders through place_order.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.qb_guard_replacement_orders()
RETURNS TRIGGER
LANGUAGE plpgsql SET search_path = public
AS $$
BEGIN
    IF (NEW.payment_method = 'replacement' OR NEW.replacement_for IS NOT NULL)
       -- Only resolve_support_ticket() sets this flag. (No exemption by role:
       -- place_order itself runs as the database owner.)
       AND COALESCE(current_setting('qb.replacement', true), '') <> 'on' THEN
        RAISE EXCEPTION 'NOT_ALLOWED' USING DETAIL = 'Replacement orders are created by support staff.';
    END IF;
    RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS qb_guard_replacement_orders ON public.orders;
CREATE TRIGGER qb_guard_replacement_orders
    BEFORE INSERT OR UPDATE OF payment_method, replacement_for ON public.orders
    FOR EACH ROW EXECUTE FUNCTION public.qb_guard_replacement_orders();

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.qb_rupees(p_paise BIGINT)
RETURNS TEXT LANGUAGE sql IMMUTABLE AS $$
    SELECT '₹' || CASE WHEN p_paise % 100 = 0 THEN (p_paise / 100)::TEXT
                       ELSE to_char(p_paise / 100.0, 'FM999999990.00') END;
$$;

-- How many of an order line are already replaced/refunded (not cancelled).
CREATE OR REPLACE FUNCTION public.qb_item_resolved_qty(p_order_item_id UUID)
RETURNS INT LANGUAGE sql STABLE SET search_path = public AS $$
    SELECT COALESCE(SUM(ri.quantity), 0)::INT
    FROM public.ticket_resolution_items ri
    JOIN public.ticket_resolutions r ON r.id = ri.resolution_id
    WHERE ri.order_item_id = p_order_item_id AND r.status <> 'cancelled';
$$;

-- Share of the order's coupon discount carried by each rupee of items (0..1).
CREATE OR REPLACE FUNCTION public.qb_order_discount_ratio(o public.orders)
RETURNS NUMERIC LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN o.item_total > 0
                THEN LEAST(GREATEST(COALESCE(o.discount_amount, 0), 0), o.item_total) / o.item_total
                ELSE 1 END;
$$;

-- Most that can be refunded on an order: what was paid, without the tip.
CREATE OR REPLACE FUNCTION public.qb_order_refund_cap_paise(o public.orders)
RETURNS INT LANGUAGE sql IMMUTABLE AS $$
    SELECT GREATEST(round((COALESCE(o.grand_total, 0) - COALESCE(o.tip_amount, 0)) * 100), 0)::INT;
$$;

CREATE OR REPLACE FUNCTION public.qb_order_refunded_paise(p_order_id UUID)
RETURNS INT LANGUAGE sql STABLE SET search_path = public AS $$
    SELECT COALESCE(SUM(amount_paise), 0)::INT FROM public.ticket_resolutions
    WHERE order_id = p_order_id AND kind = 'refund' AND status <> 'cancelled';
$$;

-- Adds a line to a ticket's conversation. Internal lines are staff-only.
CREATE OR REPLACE FUNCTION public.qb_ticket_say(p_ticket_id UUID, p_body TEXT, p_internal BOOLEAN DEFAULT false)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
    INSERT INTO public.support_messages (ticket_id, sender_role, sender_name, body, is_internal_note)
    VALUES (p_ticket_id, 'system', 'QuickBasket', left(p_body, 2000), p_internal);
    UPDATE public.support_tickets SET last_message_at = clock_timestamp(), updated_at = NOW() WHERE id = p_ticket_id;
END $$;

-- When nothing is pending any more, the ticket is resolved.
CREATE OR REPLACE FUNCTION public.qb_ticket_finish_if_done(p_ticket_id UUID)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    t public.support_tickets%ROWTYPE;
BEGIN
    SELECT * INTO t FROM public.support_tickets WHERE id = p_ticket_id FOR UPDATE;
    IF NOT FOUND OR t.status NOT IN ('open', 'in_progress') THEN RETURN; END IF;
    IF EXISTS (SELECT 1 FROM public.ticket_resolutions WHERE ticket_id = t.id AND status = 'pending') THEN RETURN; END IF;
    IF NOT EXISTS (SELECT 1 FROM public.ticket_resolutions WHERE ticket_id = t.id AND status = 'completed') THEN RETURN; END IF;
    UPDATE public.support_tickets SET status = 'resolved', resolved_at = NOW(), updated_at = NOW() WHERE id = t.id;
    PERFORM public.qb_ticket_say(t.id, 'Support marked this ticket as resolved. Reply here if you still need help.', t.is_internal);
END $$;

-- "2 × Milk (500 ml), 1 × Eggs (6 pc)"
CREATE OR REPLACE FUNCTION public.qb_resolution_items_text(p_resolution_id UUID)
RETURNS TEXT LANGUAGE sql STABLE SET search_path = public AS $$
    SELECT string_agg(ri.quantity || ' × ' || oi.product_name || ' (' || oi.variant_unit || ')', ', ' ORDER BY oi.product_name)
    FROM public.ticket_resolution_items ri JOIN public.order_items oi ON oi.id = ri.order_item_id
    WHERE ri.resolution_id = p_resolution_id;
$$;

-- ---------------------------------------------------------------------------
-- What staff can resolve on a ticket (items, amounts, earlier resolutions)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.ticket_resolution_options(p_ticket_id UUID)
RETURNS JSONB
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    t public.support_tickets%ROWTYPE;
    o public.orders%ROWTYPE;
    v_ratio NUMERIC;
    v_reason TEXT;
BEGIN
    IF NOT public.is_order_staff() THEN RAISE EXCEPTION 'NOT_ALLOWED' USING DETAIL = 'Support staff only.'; END IF;
    SELECT * INTO t FROM public.support_tickets WHERE id = p_ticket_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'TICKET_NOT_FOUND'; END IF;
    IF t.order_id IS NULL THEN
        RETURN jsonb_build_object('ticket_id', t.id, 'can_resolve', false,
            'reason', 'This ticket is not linked to an order.', 'items', '[]'::jsonb, 'resolutions', '[]'::jsonb);
    END IF;
    SELECT * INTO o FROM public.orders WHERE id = t.order_id;
    v_ratio := public.qb_order_discount_ratio(o);
    v_reason := CASE
        WHEN t.raised_by_role = 'rider' THEN 'Replacements and refunds are for customer tickets.'
        WHEN t.status = 'closed' THEN 'This ticket is closed. Reopen it first.'
        WHEN o.order_status::TEXT <> 'delivered' THEN 'Available after the order is delivered.'
    END;

    RETURN jsonb_build_object(
        'ticket_id', t.id,
        'can_resolve', v_reason IS NULL,
        'reason', v_reason,
        'order', jsonb_build_object(
            'id', o.id, 'order_number', o.order_number, 'status', o.order_status,
            'payment_method', o.payment_method, 'is_real_money', o.payment_method = 'cod',
            'is_replacement', o.replacement_for IS NOT NULL,
            'item_total', o.item_total, 'discount_amount', o.discount_amount,
            'grand_total', o.grand_total, 'tip_amount', o.tip_amount,
            'refund_cap_paise', public.qb_order_refund_cap_paise(o),
            'refunded_paise', public.qb_order_refunded_paise(o.id)),
        'items', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'order_item_id', oi.id,
                'product_name', oi.product_name,
                'variant_unit', oi.variant_unit,
                'unit_price', oi.unit_price,
                'quantity', oi.quantity,
                'resolved_qty', public.qb_item_resolved_qty(oi.id),
                'remaining', GREATEST(oi.quantity - public.qb_item_resolved_qty(oi.id), 0),
                'refund_each_paise', round(oi.unit_price * (1 - v_ratio) * 100)::INT,
                'in_stock', CASE WHEN p.inventory_mode = 'shared'
                                 THEN GREATEST((p.shared_stock - p.shared_reserved) / GREATEST(pv.pack_size, 1), 0)
                                 ELSE GREATEST(pv.stock_quantity - pv.reserved_quantity, 0) END)
                ORDER BY oi.product_name)
            FROM public.order_items oi
            LEFT JOIN public.product_variants pv ON pv.id = oi.variant_id
            LEFT JOIN public.products p ON p.id = pv.product_id
            WHERE oi.order_id = o.id), '[]'::jsonb),
        'resolutions', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'id', r.id, 'kind', r.kind, 'status', r.status,
                'amount_paise', r.amount_paise, 'is_real_money', r.is_real_money,
                'payout_method', r.payout_method, 'payout_reference', r.payout_reference,
                'note', r.note, 'cancelled_reason', r.cancelled_reason,
                'created_at', r.created_at, 'completed_at', r.completed_at,
                'created_by_name', (SELECT full_name FROM public.profiles WHERE id = r.created_by),
                'replacement_order_id', r.replacement_order_id,
                'replacement_order_number', ro.order_number,
                'replacement_order_status', ro.order_status,
                'items_text', public.qb_resolution_items_text(r.id))
                ORDER BY r.created_at)
            FROM public.ticket_resolutions r
            LEFT JOIN public.orders ro ON ro.id = r.replacement_order_id
            WHERE r.ticket_id = t.id), '[]'::jsonb));
END $$;

-- ---------------------------------------------------------------------------
-- Replace or refund items from a ticket
--   p_items: [{ "order_item_id": "...", "quantity": 1 }, ...]
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.resolve_support_ticket(p_ticket_id UUID, p_kind TEXT, p_items JSONB, p_note TEXT DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    t public.support_tickets%ROWTYPE;
    o public.orders%ROWTYPE;
    v_new public.orders%ROWTYPE;
    v_res public.ticket_resolutions%ROWTYPE;
    r RECORD;
    v_ratio NUMERIC;
    v_lines JSONB := '[]'::jsonb;
    v_place JSONB := '[]'::jsonb;
    v_total INT := 0;
    v_amount INT;
    v_cap INT;
    v_done INT;
    v_note TEXT := NULLIF(btrim(COALESCE(p_note, '')), '');
    v_me TEXT := COALESCE((SELECT full_name FROM public.profiles WHERE id = auth.uid()), 'A team member');
    v_placed JSONB;
    v_items TEXT;
BEGIN
    IF NOT public.is_order_staff() THEN RAISE EXCEPTION 'NOT_ALLOWED' USING DETAIL = 'Support staff only.'; END IF;
    IF p_kind IS NULL OR p_kind NOT IN ('replacement', 'refund') THEN
        RAISE EXCEPTION 'INVALID_KIND' USING DETAIL = 'Choose a replacement or a refund.';
    END IF;
    IF char_length(v_note) > 500 THEN RAISE EXCEPTION 'MESSAGE_TOO_LONG' USING DETAIL = 'Keep the note under 500 characters.'; END IF;

    SELECT * INTO t FROM public.support_tickets WHERE id = p_ticket_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'TICKET_NOT_FOUND'; END IF;
    IF t.status = 'closed' THEN RAISE EXCEPTION 'TICKET_CLOSED' USING DETAIL = 'This ticket is closed. Reopen it first.'; END IF;
    IF t.order_id IS NULL THEN RAISE EXCEPTION 'ORDER_REQUIRED' USING DETAIL = 'This ticket is not linked to an order.'; END IF;
    IF t.raised_by_role = 'rider' THEN
        RAISE EXCEPTION 'NOT_ALLOWED' USING DETAIL = 'Replacements and refunds are for customer tickets.';
    END IF;

    -- Locking the order serialises resolutions on it (no double refunds).
    SELECT * INTO o FROM public.orders WHERE id = t.order_id FOR UPDATE;
    IF o.order_status::TEXT <> 'delivered' THEN
        RAISE EXCEPTION 'ORDER_NOT_DELIVERED' USING DETAIL = 'Replacements and refunds can be given after the order is delivered.';
    END IF;
    IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
        RAISE EXCEPTION 'INVALID_QUANTITY' USING DETAIL = 'Choose at least one item.';
    END IF;
    v_ratio := public.qb_order_discount_ratio(o);

    FOR r IN
        SELECT x.id_txt, x.qty, x.bad, oi.id, oi.variant_id, oi.product_name, oi.variant_unit, oi.unit_price, oi.quantity AS ordered
        FROM (SELECT e->>'order_item_id' AS id_txt,
                     SUM(CASE WHEN (e->>'quantity') ~ '^[0-9]{1,4}$' THEN (e->>'quantity')::INT END) AS qty,
                     bool_or((e->>'quantity') IS NULL OR (e->>'quantity') !~ '^[0-9]{1,4}$') AS bad
              FROM jsonb_array_elements(p_items) e GROUP BY 1) x
        LEFT JOIN public.order_items oi ON oi.id::TEXT = x.id_txt AND oi.order_id = o.id
        ORDER BY x.id_txt
    LOOP
        IF r.id IS NULL THEN RAISE EXCEPTION 'NOT_IN_ORDER' USING DETAIL = 'That item is not part of this order.'; END IF;
        IF r.bad OR r.qty IS NULL OR r.qty < 1 THEN
            RAISE EXCEPTION 'INVALID_QUANTITY' USING DETAIL = 'Quantities are whole numbers from 1.';
        END IF;
        v_done := public.qb_item_resolved_qty(r.id);
        IF r.qty > r.ordered - v_done THEN
            RAISE EXCEPTION 'QUANTITY_TOO_HIGH' USING DETAIL = format('Only %s of %s (%s) can still be replaced or refunded.',
                GREATEST(r.ordered - v_done, 0), r.product_name, r.variant_unit);
        END IF;
        v_amount := CASE WHEN p_kind = 'refund' THEN round(r.unit_price * r.qty * (1 - v_ratio) * 100)::INT ELSE 0 END;
        v_total := v_total + v_amount;
        v_lines := v_lines || jsonb_build_object('order_item_id', r.id, 'quantity', r.qty, 'amount_paise', v_amount);
        v_place := v_place || jsonb_build_object('variant_id', r.variant_id, 'quantity', r.qty);
    END LOOP;

    IF p_kind = 'refund' THEN
        v_cap := public.qb_order_refund_cap_paise(o);
        IF v_total <= 0 THEN
            RAISE EXCEPTION 'REFUND_TOO_HIGH' USING DETAIL = 'The customer paid nothing for these items, so there is nothing to refund.';
        END IF;
        IF public.qb_order_refunded_paise(o.id) + v_total > v_cap THEN
            RAISE EXCEPTION 'REFUND_TOO_HIGH' USING DETAIL = format('Refunds on this order cannot exceed what was paid (%s). Already refunded: %s.',
                public.qb_rupees(v_cap), public.qb_rupees(public.qb_order_refunded_paise(o.id)));
        END IF;
    END IF;

    INSERT INTO public.ticket_resolutions (ticket_id, order_id, kind, amount_paise, is_real_money, note, created_by)
    VALUES (t.id, o.id, p_kind, v_total, p_kind = 'refund' AND o.payment_method = 'cod', v_note, auth.uid())
    RETURNING * INTO v_res;
    INSERT INTO public.ticket_resolution_items (resolution_id, order_item_id, quantity, amount_paise)
    SELECT v_res.id, (l->>'order_item_id')::UUID, (l->>'quantity')::INT, (l->>'amount_paise')::INT
    FROM jsonb_array_elements(v_lines) l;
    v_items := public.qb_resolution_items_text(v_res.id);

    IF p_kind = 'replacement' THEN
        -- The normal order engine reserves stock (refuses if short; then nothing is saved).
        PERFORM set_config('qb.order_write', 'on', true);
        PERFORM set_config('qb.replacement', 'on', true);
        v_placed := public.qb_place_order_impl(jsonb_build_object(
            'order_number', o.order_number || '-R' || (1 + (SELECT count(*) FROM public.orders WHERE replacement_for = o.id)),
            'payment_method', 'replacement',
            'payment_status', 'captured',
            'delivery_fee', 0, 'taxes', 0, 'discount_amount', 0, 'grand_total', 0,
            'delivery_instructions', 'Free replacement for ' || o.order_number), v_place);
        UPDATE public.orders SET
            user_id = o.user_id,              -- the customer, not the staff member who created it
            address_id = o.address_id,
            discount_amount = item_total,     -- free: the whole value is discounted
            grand_total = 0,
            replacement_for = o.id
        WHERE id = (v_placed->>'id')::UUID
        RETURNING * INTO v_new;
        UPDATE public.ticket_resolutions SET replacement_order_id = v_new.id WHERE id = v_res.id RETURNING * INTO v_res;

        PERFORM public.qb_ticket_say(t.id, format('Good news! We are sending you a free replacement: %s. Track it as order %s in My Orders.',
            v_items, v_new.order_number), t.is_internal);
        PERFORM public.qb_ticket_say(t.id, format('%s created replacement order %s (%s).%s', v_me, v_new.order_number, v_items,
            COALESCE(' Note: ' || v_note, '')), true);
    ELSE
        PERFORM public.qb_ticket_say(t.id, CASE WHEN v_res.is_real_money
            THEN format('Refund of %s approved for %s. We will send it to you and confirm here.', public.qb_rupees(v_total), v_items)
            ELSE format('Refund of %s approved for %s. This order was paid in Test Mode, so no real money moves.', public.qb_rupees(v_total), v_items)
            END, t.is_internal);
        PERFORM public.qb_ticket_say(t.id, format('%s approved a refund of %s (%s)%s.%s', v_me, public.qb_rupees(v_total), v_items,
            CASE WHEN v_res.is_real_money THEN ' - real money due to the customer' ELSE ' - Test Mode, not real money' END,
            COALESCE(' Note: ' || v_note, '')), true);
    END IF;

    UPDATE public.support_tickets SET
        status = CASE WHEN status IN ('open', 'resolved') THEN 'in_progress' ELSE status END,
        resolved_at = NULL,
        assigned_to = COALESCE(assigned_to, (SELECT id FROM public.profiles WHERE id = auth.uid())),
        updated_at = NOW()
    WHERE id = t.id;

    RETURN to_jsonb(v_res) || jsonb_build_object('items', v_lines, 'items_text', v_items,
        'replacement_order_number', v_new.order_number);
END $$;

-- ---------------------------------------------------------------------------
-- Staff record how a due refund was paid (the app never moves money)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.mark_refund_paid(p_resolution_id UUID, p_method TEXT, p_reference TEXT DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    r public.ticket_resolutions%ROWTYPE;
    t public.support_tickets%ROWTYPE;
    v_ref TEXT := NULLIF(btrim(COALESCE(p_reference, '')), '');
    v_method TEXT;
BEGIN
    IF NOT public.is_order_staff() THEN RAISE EXCEPTION 'NOT_ALLOWED' USING DETAIL = 'Support staff only.'; END IF;
    SELECT * INTO r FROM public.ticket_resolutions WHERE id = p_resolution_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'RESOLUTION_NOT_FOUND'; END IF;
    IF r.kind <> 'refund' OR r.status <> 'pending' THEN
        RAISE EXCEPTION 'REFUND_NOT_PENDING' USING DETAIL = 'This refund is not waiting to be paid.';
    END IF;
    IF r.is_real_money THEN
        IF p_method IS NULL OR p_method NOT IN ('upi', 'cash', 'bank') THEN
            RAISE EXCEPTION 'INVALID_KIND' USING DETAIL = 'Choose how the refund was paid: UPI, cash or bank transfer.';
        END IF;
        v_method := p_method;
    ELSE
        v_method := 'simulated';  -- Test Mode order: nothing real to pay
    END IF;
    IF char_length(v_ref) > 100 THEN RAISE EXCEPTION 'MESSAGE_TOO_LONG' USING DETAIL = 'Keep the reference under 100 characters.'; END IF;

    UPDATE public.ticket_resolutions SET status = 'completed', payout_method = v_method, payout_reference = v_ref,
        completed_by = auth.uid(), completed_at = clock_timestamp()
    WHERE id = r.id RETURNING * INTO r;

    SELECT * INTO t FROM public.support_tickets WHERE id = r.ticket_id;
    PERFORM public.qb_ticket_say(t.id, CASE WHEN r.is_real_money
        THEN format('Your refund of %s was sent by %s%s.', public.qb_rupees(r.amount_paise),
                    CASE v_method WHEN 'upi' THEN 'UPI' WHEN 'cash' THEN 'cash' ELSE 'bank transfer' END,
                    COALESCE(' (reference ' || v_ref || ')', ''))
        ELSE format('Test Mode refund of %s recorded. No real money was moved.', public.qb_rupees(r.amount_paise)) END,
        t.is_internal);
    PERFORM public.qb_ticket_finish_if_done(t.id);
    RETURN to_jsonb(r);
END $$;

-- Withdraw a refund that has not been paid. (A replacement is withdrawn by
-- cancelling its order; that updates the resolution automatically.)
CREATE OR REPLACE FUNCTION public.cancel_ticket_resolution(p_resolution_id UUID, p_reason TEXT)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    r public.ticket_resolutions%ROWTYPE;
    t public.support_tickets%ROWTYPE;
    v_reason TEXT := NULLIF(btrim(COALESCE(p_reason, '')), '');
BEGIN
    IF NOT public.is_order_staff() THEN RAISE EXCEPTION 'NOT_ALLOWED' USING DETAIL = 'Support staff only.'; END IF;
    IF v_reason IS NULL THEN RAISE EXCEPTION 'REASON_REQUIRED' USING DETAIL = 'Give a reason for withdrawing the refund.'; END IF;
    SELECT * INTO r FROM public.ticket_resolutions WHERE id = p_resolution_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'RESOLUTION_NOT_FOUND'; END IF;
    IF r.kind = 'replacement' THEN
        RAISE EXCEPTION 'NOT_ALLOWED' USING DETAIL = 'To stop a replacement, cancel the replacement order. The ticket updates automatically.';
    END IF;
    IF r.status <> 'pending' THEN RAISE EXCEPTION 'REFUND_NOT_PENDING' USING DETAIL = 'Only a refund that is still due can be withdrawn.'; END IF;
    UPDATE public.ticket_resolutions SET status = 'cancelled', cancelled_reason = left(v_reason, 300)
    WHERE id = r.id RETURNING * INTO r;
    SELECT * INTO t FROM public.support_tickets WHERE id = r.ticket_id;
    PERFORM public.qb_ticket_say(t.id, format('The refund of %s was withdrawn: %s', public.qb_rupees(r.amount_paise), left(v_reason, 300)), t.is_internal);
    RETURN to_jsonb(r);
END $$;

-- ---------------------------------------------------------------------------
-- A replacement order delivered / cancelled updates its resolution
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.qb_replacement_order_status()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    r public.ticket_resolutions%ROWTYPE;
    t public.support_tickets%ROWTYPE;
BEGIN
    IF NEW.order_status::TEXT NOT IN ('delivered', 'cancelled') THEN RETURN NEW; END IF;
    FOR r IN SELECT * FROM public.ticket_resolutions
             WHERE replacement_order_id = NEW.id AND status = 'pending' FOR UPDATE
    LOOP
        SELECT * INTO t FROM public.support_tickets WHERE id = r.ticket_id;
        IF NEW.order_status::TEXT = 'delivered' THEN
            UPDATE public.ticket_resolutions SET status = 'completed', completed_at = clock_timestamp() WHERE id = r.id;
            PERFORM public.qb_ticket_say(t.id, format('Your replacement order %s was delivered.', NEW.order_number), t.is_internal);
            PERFORM public.qb_ticket_finish_if_done(t.id);
        ELSE
            UPDATE public.ticket_resolutions SET status = 'cancelled', cancelled_reason = 'Replacement order cancelled'
            WHERE id = r.id;
            PERFORM public.qb_ticket_say(t.id, format('The replacement order %s was cancelled. Support will update you here.', NEW.order_number), t.is_internal);
            PERFORM public.qb_ticket_say(t.id, format('Replacement order %s was cancelled. Its items can be replaced or refunded again.', NEW.order_number), true);
            UPDATE public.support_tickets SET status = 'in_progress', resolved_at = NULL WHERE id = t.id AND status IN ('open', 'resolved');
        END IF;
    END LOOP;
    RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS qb_replacement_order_status ON public.orders;
CREATE TRIGGER qb_replacement_order_status
    AFTER UPDATE OF order_status ON public.orders
    FOR EACH ROW
    WHEN (NEW.replacement_for IS NOT NULL AND OLD.order_status IS DISTINCT FROM NEW.order_status)
    EXECUTE FUNCTION public.qb_replacement_order_status();

-- ---------------------------------------------------------------------------
-- Grants
-- ---------------------------------------------------------------------------
REVOKE ALL ON FUNCTION public.qb_rupees(BIGINT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.qb_item_resolved_qty(UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.qb_order_discount_ratio(public.orders) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.qb_order_refund_cap_paise(public.orders) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.qb_order_refunded_paise(UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.qb_ticket_say(UUID, TEXT, BOOLEAN) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.qb_ticket_finish_if_done(UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.qb_resolution_items_text(UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.ticket_resolution_options(UUID) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.resolve_support_ticket(UUID, TEXT, JSONB, TEXT) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.mark_refund_paid(UUID, TEXT, TEXT) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.cancel_ticket_resolution(UUID, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.ticket_resolution_options(UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION public.resolve_support_ticket(UUID, TEXT, JSONB, TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.mark_refund_paid(UUID, TEXT, TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cancel_ticket_resolution(UUID, TEXT) TO authenticated;
