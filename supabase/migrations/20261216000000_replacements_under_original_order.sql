-- ============================================================================
-- QUICK BASKET: show replacements under the customer's original order
--
-- The store and the rider still handle a replacement as its own order. The
-- customer sees it inside the order it replaces. This migration:
--
--   1. Identifies replacements by orders.replacement_for (the foreign key from
--      20261210000000_ticket_resolutions.sql), never by the "-R1" in the number.
--      orders.original_order_number is kept by the database, for display only.
--   2. Gives every replacement delivery its own OTP from a secure random source,
--      different from the original order's and from other replacements of it.
--   3. Lets customers read the refunds on their own orders. A refund reads as
--      refunded only after staff record the actual payment; UPI and bank
--      refunds need the transaction id. Test Mode refunds are never "refunded".
--   4. Keeps rating and tipping on the original order only, and never marks a
--      cancelled free replacement as refunded.
--
-- Needs 20261210000000_ticket_resolutions.sql. Safe to run more than once.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. Replacement rules on orders
-- ---------------------------------------------------------------------------
ALTER TABLE public.orders ADD COLUMN IF NOT EXISTS original_order_number TEXT;
COMMENT ON COLUMN public.orders.original_order_number IS
    'Display only: number of the order the customer placed. Kept by qb_replacement_rules from replacement_for.';

-- A 4-digit code from the cryptographic generator behind gen_random_uuid()
-- (random() is predictable), not used by the original
-- order or by its other replacements.
CREATE OR REPLACE FUNCTION public.qb_secure_delivery_otp(p_original UUID)
RETURNS TEXT
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    v TEXT;
BEGIN
    LOOP
        v := (1000 + ('x' || substr(replace(gen_random_uuid()::TEXT, '-', ''), 1, 8))::BIT(32)::BIGINT % 9000)::TEXT;
        EXIT WHEN NOT EXISTS (SELECT 1 FROM public.orders
                              WHERE (id = p_original OR replacement_for = p_original) AND delivery_otp = v);
    END LOOP;
    RETURN v;
END $$;

CREATE OR REPLACE FUNCTION public.qb_replacement_rules()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    IF NEW.replacement_for IS NULL THEN
        NEW.original_order_number := NULL;
        RETURN NEW;
    END IF;
    -- A replacement of a replacement still belongs to the first order.
    SELECT COALESCE(p.original_order_number, p.order_number) INTO NEW.original_order_number
    FROM public.orders p WHERE p.id = NEW.replacement_for;

    IF TG_OP = 'INSERT' OR OLD.replacement_for IS DISTINCT FROM NEW.replacement_for THEN
        NEW.delivery_otp := public.qb_secure_delivery_otp(NEW.replacement_for);
        NEW.otp_attempts := 0;
        NEW.otp_expires_at := NULL;
    END IF;
    -- Nothing was paid for a replacement, so cancelling it refunds nothing.
    IF TG_OP = 'UPDATE' AND NEW.order_status::TEXT = 'cancelled' THEN
        NEW.refund_status := 'none';
        NEW.payment_status := OLD.payment_status;
    END IF;
    RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS qb_replacement_rules ON public.orders;
CREATE TRIGGER qb_replacement_rules
    BEFORE INSERT OR UPDATE ON public.orders
    FOR EACH ROW EXECUTE FUNCTION public.qb_replacement_rules();

-- Replacements made before this migration: fill in the original's number, and
-- a fresh OTP for any still on its way that shares the original's code.
-- (Oldest first, so a replacement of a replacement finds the first order.)
DO $$
DECLARE
    r RECORD;
BEGIN
    FOR r IN SELECT id FROM public.orders WHERE replacement_for IS NOT NULL ORDER BY created_at, order_number LOOP
        UPDATE public.orders SET original_order_number = NULL WHERE id = r.id; -- the trigger fills it in
    END LOOP;
END $$;
UPDATE public.orders r SET delivery_otp = public.qb_secure_delivery_otp(r.replacement_for)
FROM public.orders o
WHERE o.id = r.replacement_for AND r.delivery_otp = o.delivery_otp
  AND r.order_status::TEXT NOT IN ('delivered', 'cancelled');

-- ---------------------------------------------------------------------------
-- 2. Ratings and tips stay on the original order
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.qb_not_on_replacements()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM public.orders WHERE id = NEW.order_id AND replacement_for IS NOT NULL) THEN
        RAISE EXCEPTION 'REPLACEMENT_ORDER'
            USING DETAIL = 'This is a free replacement. Rate or tip on the original order instead.';
    END IF;
    RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS qb_not_on_replacements ON public.rider_reviews;
CREATE TRIGGER qb_not_on_replacements BEFORE INSERT ON public.rider_reviews
    FOR EACH ROW EXECUTE FUNCTION public.qb_not_on_replacements();
DROP TRIGGER IF EXISTS qb_not_on_replacements ON public.product_reviews;
CREATE TRIGGER qb_not_on_replacements BEFORE INSERT ON public.product_reviews
    FOR EACH ROW EXECUTE FUNCTION public.qb_not_on_replacements();
DROP TRIGGER IF EXISTS qb_not_on_replacements ON public.tips;
CREATE TRIGGER qb_not_on_replacements BEFORE INSERT ON public.tips
    FOR EACH ROW EXECUTE FUNCTION public.qb_not_on_replacements();

-- A customer's ticket about a replacement is titled with the original order.
-- (Staff still see the replacement's own number next to the ticket.)
CREATE OR REPLACE FUNCTION public.qb_ticket_subject_for_replacement()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    IF NEW.raised_by_role = 'customer' AND NEW.order_id IS NOT NULL THEN
        NEW.subject := COALESCE(
            (SELECT replace(NEW.subject, o.order_number, o.original_order_number || ' (replacement)')
             FROM public.orders o WHERE o.id = NEW.order_id AND o.replacement_for IS NOT NULL),
            NEW.subject);
    END IF;
    RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS qb_ticket_subject_for_replacement ON public.support_tickets;
CREATE TRIGGER qb_ticket_subject_for_replacement BEFORE INSERT ON public.support_tickets
    FOR EACH ROW EXECUTE FUNCTION public.qb_ticket_subject_for_replacement();

-- ---------------------------------------------------------------------------
-- 3. Refunds: confirmed only by a recorded payment
-- ---------------------------------------------------------------------------
-- The database itself refuses a completed refund without a payment record.
-- NOT VALID: refunds recorded earlier are left as they are.
ALTER TABLE public.ticket_resolutions DROP CONSTRAINT IF EXISTS ticket_refund_completed_needs_payment;
ALTER TABLE public.ticket_resolutions ADD CONSTRAINT ticket_refund_completed_needs_payment CHECK (
    kind <> 'refund' OR status <> 'completed'
    OR (completed_at IS NOT NULL AND completed_by IS NOT NULL AND payout_method IS NOT NULL
        AND is_real_money = (payout_method <> 'simulated')
        AND (payout_method NOT IN ('upi', 'bank') OR payout_reference IS NOT NULL))
) NOT VALID;

-- Same as before, but UPI and bank refunds need the transaction id.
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
        -- The customer is told "refunded" because of this record, so a transfer
        -- needs its transaction id. Cash is confirmed by the staff member.
        IF v_method IN ('upi', 'bank') AND char_length(COALESCE(v_ref, '')) < 4 THEN
            RAISE EXCEPTION 'REFERENCE_REQUIRED' USING DETAIL = 'Enter the UPI or bank transaction id of the payment you made.';
        END IF;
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

-- The customer's refunds, with a state the app shows as is:
--   due            approved, not paid yet
--   refunded       staff recorded the actual payment
--   test_recorded  Test Mode order: no real money moved
--   withdrawn      not going to be paid
CREATE OR REPLACE FUNCTION public.my_order_refunds()
RETURNS JSONB
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'id', r.id,
        'order_id', r.order_id,
        'amount_paise', r.amount_paise,
        'state', CASE
            WHEN r.status = 'cancelled' THEN 'withdrawn'
            WHEN r.status = 'pending' THEN 'due'
            WHEN r.is_real_money AND r.payout_method IN ('upi', 'cash', 'bank') AND r.completed_at IS NOT NULL THEN 'refunded'
            ELSE 'test_recorded' END,
        'is_real_money', r.is_real_money,
        'payout_method', r.payout_method,
        'payout_reference', r.payout_reference,
        'items_text', public.qb_resolution_items_text(r.id),
        'created_at', r.created_at,
        'completed_at', r.completed_at) ORDER BY r.created_at), '[]'::jsonb)
    FROM public.ticket_resolutions r
    JOIN public.orders o ON o.id = r.order_id
    WHERE r.kind = 'refund' AND auth.uid() IS NOT NULL AND o.user_id = auth.uid();
$$;

-- ---------------------------------------------------------------------------
-- 4. Ticket messages name the original order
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

        PERFORM public.qb_ticket_say(t.id, format('Good news! We are sending you a free replacement: %s. Track it under order %s in My Orders.',
            v_items, v_new.original_order_number), t.is_internal);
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
            PERFORM public.qb_ticket_say(t.id, format('Your replacement for order %s was delivered.', COALESCE(NEW.original_order_number, NEW.order_number)), t.is_internal);
            PERFORM public.qb_ticket_finish_if_done(t.id);
        ELSE
            UPDATE public.ticket_resolutions SET status = 'cancelled', cancelled_reason = 'Replacement order cancelled'
            WHERE id = r.id;
            PERFORM public.qb_ticket_say(t.id, format('The replacement for order %s was cancelled. Support will update you here.', COALESCE(NEW.original_order_number, NEW.order_number)), t.is_internal);
            PERFORM public.qb_ticket_say(t.id, format('Replacement order %s was cancelled. Its items can be replaced or refunded again.', NEW.order_number), true);
            UPDATE public.support_tickets SET status = 'in_progress', resolved_at = NULL WHERE id = t.id AND status IN ('open', 'resolved');
        END IF;
    END LOOP;
    RETURN NEW;
END $$;

-- ---------------------------------------------------------------------------
-- 5. Customers see the original order number on tickets and delivery chats;
--    staff and riders keep seeing the replacement number.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.my_support_tickets()
RETURNS JSONB
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
    SELECT COALESCE(jsonb_agg(x ORDER BY x.last_at DESC), '[]'::jsonb) FROM (
        SELECT t.id, t.ticket_number, t.category, t.subject, t.status, t.priority, t.order_id,
               CASE WHEN t.raised_by_role = 'rider' THEN o.order_number
                    ELSE COALESCE(o.original_order_number, o.order_number) END AS order_number, t.created_at, t.resolved_at,
               COALESCE(t.last_message_at, t.created_at) AS last_at,
               (SELECT left(COALESCE(m.body, 'Photo'), 120) FROM public.support_messages m
                 WHERE m.ticket_id = t.id AND NOT m.is_internal_note ORDER BY m.created_at DESC LIMIT 1) AS last_message,
               (SELECT count(*) FROM public.support_messages m
                 WHERE m.ticket_id = t.id AND NOT m.is_internal_note AND m.sender_role IN ('staff', 'system')
                   AND m.created_at > COALESCE((SELECT r.last_read_at FROM public.support_ticket_reads r
                                                WHERE r.ticket_id = t.id AND r.user_id = auth.uid()), '-infinity'))::int AS unread
        FROM public.support_tickets t
        LEFT JOIN public.orders o ON o.id = t.order_id
        WHERE auth.uid() IS NOT NULL AND NOT t.is_internal
          AND (t.raised_by = auth.uid()
               OR (t.raised_by_rider IS NOT NULL AND t.raised_by_rider = public.current_rider_id()))
    ) x;
$$;

CREATE OR REPLACE FUNCTION public.support_ticket_thread(p_ticket_id UUID)
RETURNS JSONB
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    v_staff BOOLEAN := public.is_order_staff();
    v_res JSONB;
BEGIN
    IF auth.uid() IS NULL OR NOT (v_staff OR public.qb_owns_ticket(p_ticket_id)) THEN
        RAISE EXCEPTION 'TICKET_NOT_FOUND';
    END IF;
    SELECT jsonb_build_object(
        'ticket', to_jsonb(t) || jsonb_build_object(
            'order_number', CASE WHEN v_staff OR t.raised_by_role = 'rider' THEN o.order_number
                                 ELSE COALESCE(o.original_order_number, o.order_number) END,
            'order_created_at', o.created_at,
            'raiser_name', CASE WHEN v_staff THEN COALESCE(dp.name, p.full_name) END,
            'raiser_phone', CASE WHEN v_staff THEN COALESCE(dp.phone, p.phone_number) END,
            'assigned_name', CASE WHEN v_staff THEN a.full_name END,
            'assigned_to_me', CASE WHEN v_staff THEN t.assigned_to = auth.uid() END),
        'messages', COALESCE((
            SELECT jsonb_agg((to_jsonb(m) - 'sender_id') || jsonb_build_object('mine', m.sender_id = auth.uid())
                             ORDER BY m.created_at)
            FROM public.support_messages m
            WHERE m.ticket_id = t.id AND (v_staff OR NOT m.is_internal_note)), '[]'::jsonb))
    INTO v_res
    FROM public.support_tickets t
    LEFT JOIN public.orders o ON o.id = t.order_id
    LEFT JOIN public.profiles p ON p.id = t.raised_by
    LEFT JOIN public.delivery_partners dp ON dp.id = t.raised_by_rider
    LEFT JOIN public.profiles a ON a.id = t.assigned_to
    WHERE t.id = p_ticket_id;
    RETURN v_res;
END $$;

CREATE OR REPLACE FUNCTION public.order_chat(p_order_id UUID)
RETURNS JSONB
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    o public.orders%ROWTYPE;
    v_role TEXT := public.qb_order_chat_role(p_order_id);
    v_rider_name TEXT;
    v_customer_name TEXT;
    v_last_read TIMESTAMPTZ;
BEGIN
    IF v_role IS NULL THEN RAISE EXCEPTION 'NOT_YOUR_ORDER'; END IF;
    SELECT * INTO o FROM public.orders WHERE id = p_order_id;
    v_rider_name := split_part(btrim(COALESCE((SELECT name FROM public.delivery_partners WHERE id = o.rider_id), o.rider_name, '')), ' ', 1);
    v_customer_name := split_part(btrim(COALESCE((SELECT full_name FROM public.profiles WHERE id = o.user_id), '')), ' ', 1);
    SELECT last_read_at INTO v_last_read FROM public.order_chat_reads WHERE order_id = o.id AND user_id = auth.uid();

    RETURN jsonb_build_object(
        'order_id', o.id,
        'order_number', CASE WHEN v_role = 'customer' THEN COALESCE(o.original_order_number, o.order_number) ELSE o.order_number END,
        'role', v_role,
        'can_send', v_role IN ('customer', 'rider') AND public.qb_order_chat_open(o),
        'closed_reason', CASE
            WHEN public.qb_order_chat_open(o) THEN NULL
            WHEN o.order_status::TEXT = 'delivered' THEN 'Order delivered. The chat is closed.'
            WHEN o.order_status::TEXT = 'cancelled' THEN 'Order cancelled. The chat is closed.'
            ELSE 'Chat opens when a delivery partner is assigned.' END,
        -- First names only. Staff see both.
        'rider_name', CASE WHEN v_role IN ('customer', 'staff') THEN NULLIF(v_rider_name, '') END,
        'customer_name', CASE WHEN v_role IN ('rider', 'staff') THEN NULLIF(v_customer_name, '') END,
        'unread', (SELECT count(*) FROM public.order_chat_messages m
                   WHERE m.order_id = o.id AND m.sender_id IS DISTINCT FROM auth.uid()
                     AND m.created_at > COALESCE(v_last_read, '-infinity'))::int,
        'messages', COALESCE((
            SELECT jsonb_agg((to_jsonb(m) - 'sender_id' - 'rider_id')
                             || jsonb_build_object('mine', m.sender_id = auth.uid())
                             ORDER BY m.created_at)
            FROM public.order_chat_messages m
            WHERE m.order_id = o.id
              -- a rider who took over only sees messages from their own time on the order
              AND (v_role <> 'rider' OR m.rider_id IS NOT DISTINCT FROM o.rider_id)), '[]'::jsonb));
END $$;

CREATE OR REPLACE FUNCTION public.my_order_chat_unread()
RETURNS JSONB
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
    SELECT COALESCE(jsonb_agg(x ORDER BY x.last_at DESC), '[]'::jsonb) FROM (
        SELECT o.id AS order_id,
               CASE WHEN o.user_id = auth.uid() THEN COALESCE(o.original_order_number, o.order_number) ELSE o.order_number END AS order_number,
               count(m.id)::int AS unread,
               max(m.created_at) AS last_at,
               (array_agg(m.body ORDER BY m.created_at DESC))[1] AS last_message
        FROM public.orders o
        JOIN public.order_chat_messages m ON m.order_id = o.id
        LEFT JOIN public.order_chat_reads r ON r.order_id = o.id AND r.user_id = auth.uid()
        WHERE auth.uid() IS NOT NULL
          AND (o.user_id = auth.uid() OR (o.rider_id IS NOT NULL AND o.rider_id = public.current_rider_id()))
          AND public.qb_order_chat_open(o)
          AND m.sender_id IS DISTINCT FROM auth.uid()
          AND (o.user_id = auth.uid() OR m.rider_id IS NOT DISTINCT FROM o.rider_id)
          AND m.created_at > COALESCE(r.last_read_at, '-infinity')
        GROUP BY o.id
    ) x;
$$;

-- ---------------------------------------------------------------------------
-- 6. Riders: which order a replacement belongs to (still no delivery OTP)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE VIEW public.rider_orders_view WITH (security_barrier = true) AS
SELECT
    id, order_number, user_id, store_id, address_id, item_total, discount_amount,
    delivery_fee, taxes, grand_total, payment_method, payment_status, order_status,
    delivery_instructions, created_at, updated_at, cancelled_by, cancellation_reason,
    cancelled_at, refund_status, rider_id, rider_name, rider_phone, rider_vehicle,
    delivery_stage, assigned_at, picked_up_at, delivered_at, otp_attempts, otp_expires_at,
    tip_amount, replacement_for, original_order_number
FROM public.orders
WHERE auth.uid() IS NOT NULL
  AND ((rider_id IS NOT NULL AND rider_id = public.current_rider_id()) OR public.is_order_staff());
REVOKE ALL ON public.rider_orders_view FROM PUBLIC, anon;
GRANT SELECT ON public.rider_orders_view TO authenticated;

-- ---------------------------------------------------------------------------
-- 7. Grants (replaced functions keep the grants they already had)
-- ---------------------------------------------------------------------------
REVOKE ALL ON FUNCTION public.qb_secure_delivery_otp(UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.qb_replacement_rules() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.qb_not_on_replacements() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.qb_ticket_subject_for_replacement() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.my_order_refunds() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.my_order_refunds() TO authenticated;
