-- =============================================================================
-- Phase 2: Tips (checkout + post-delivery) and the rider earnings ledger
--
-- Separate financial records, never mixed:
--   orders.tip_amount        what the customer chose at checkout (part of the
--                            order's grand_total; protected from client edits)
--   public.tips              one row per tip: checkout or post-delivery,
--                            amount, rider, status, transaction mode
--   public.rider_earnings_ledger
--                            what a rider has EARNED (credited by the server
--                            only: post-delivery tips after Razorpay
--                            verification, checkout tips when delivered).
--                            Earned is not paid: there is NO payout table and
--                            no payout code. payout_status is always
--                            'not_paid_out' until a payout system is approved.
--   public.payment_events    Razorpay webhook events, stored once each, so a
--                            retried webhook is never processed twice.
--
-- Transaction modes:
--   test       Razorpay Test Mode. Never real money (is_real_money = false).
--   live       Razorpay Live Mode. BLOCKED by a check constraint until Live
--              Mode is separately approved.
--   cash       Checkout tip on a cash-on-delivery order, collected at the door.
--   simulated  Checkout tip on an online order: checkout payments do not go
--              through a payment gateway yet, so this is NOT real money.
--
-- All writes go through SECURITY DEFINER functions. The Razorpay functions are
-- callable only by service_role (the Edge Functions, which hold the Razorpay
-- secret). Clients can only read their own rows.
-- Re-runnable.
-- =============================================================================

-- ---------------------------------------------------------------------------
-- 1. Checkout tip on the order (protected like the other totals)
-- ---------------------------------------------------------------------------
ALTER TABLE public.orders ADD COLUMN IF NOT EXISTS tip_amount NUMERIC(10, 2) NOT NULL DEFAULT 0;
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'orders_tip_amount_range') THEN
        ALTER TABLE public.orders ADD CONSTRAINT orders_tip_amount_range CHECK (tip_amount >= 0 AND tip_amount <= 500);
    END IF;
END $$;

CREATE OR REPLACE FUNCTION public.qb_guard_order_columns()
RETURNS TRIGGER
LANGUAGE plpgsql SET search_path = public
AS $$
BEGIN
    IF COALESCE(current_setting('qb.order_write', true), '') = 'on'
       OR current_user IN ('postgres', 'service_role', 'supabase_admin') THEN
        RETURN NEW;
    END IF;

    IF NEW.order_number IS DISTINCT FROM OLD.order_number
       OR NEW.user_id IS DISTINCT FROM OLD.user_id
       OR NEW.store_id IS DISTINCT FROM OLD.store_id
       OR NEW.address_id IS DISTINCT FROM OLD.address_id
       OR NEW.item_total IS DISTINCT FROM OLD.item_total
       OR NEW.discount_amount IS DISTINCT FROM OLD.discount_amount
       OR NEW.delivery_fee IS DISTINCT FROM OLD.delivery_fee
       OR NEW.taxes IS DISTINCT FROM OLD.taxes
       OR NEW.grand_total IS DISTINCT FROM OLD.grand_total
       OR NEW.tip_amount IS DISTINCT FROM OLD.tip_amount
       OR NEW.payment_method IS DISTINCT FROM OLD.payment_method
       OR NEW.delivery_otp IS DISTINCT FROM OLD.delivery_otp
       OR NEW.otp_attempts IS DISTINCT FROM OLD.otp_attempts
       OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
        RAISE EXCEPTION 'ORDER_FIELD_PROTECTED'
            USING DETAIL = 'Totals, tip, owner, address, payment method and delivery OTP cannot be edited.';
    END IF;

    IF NEW.payment_status IS DISTINCT FROM OLD.payment_status
       AND NEW.payment_status::TEXT <> 'refunded' THEN
        RAISE EXCEPTION 'ORDER_FIELD_PROTECTED'
            USING DETAIL = 'Payment status is set by the payment server.';
    END IF;
    RETURN NEW;
END;
$$;

-- Riders see the checkout tip on their orders (still no delivery OTP).
CREATE OR REPLACE VIEW public.rider_orders_view WITH (security_barrier = true) AS
SELECT
    id, order_number, user_id, store_id, address_id, item_total, discount_amount,
    delivery_fee, taxes, grand_total, payment_method, payment_status, order_status,
    delivery_instructions, created_at, updated_at, cancelled_by, cancellation_reason,
    cancelled_at, refund_status, rider_id, rider_name, rider_phone, rider_vehicle,
    delivery_stage, assigned_at, picked_up_at, delivered_at, otp_attempts, otp_expires_at,
    tip_amount
FROM public.orders
WHERE auth.uid() IS NOT NULL
  AND ((rider_id IS NOT NULL AND rider_id = public.current_rider_id()) OR public.is_order_staff());
REVOKE ALL ON public.rider_orders_view FROM PUBLIC, anon;
GRANT SELECT ON public.rider_orders_view TO authenticated;

-- ---------------------------------------------------------------------------
-- 2. Tables
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.tips (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    order_id UUID NOT NULL REFERENCES public.orders(id) ON DELETE RESTRICT,
    customer_id UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
    rider_id UUID REFERENCES public.delivery_partners(id) ON DELETE SET NULL,
    kind TEXT NOT NULL CHECK (kind IN ('checkout', 'post_delivery')),
    amount_paise INT NOT NULL CHECK (amount_paise BETWEEN 100 AND 50000),
    -- created: Razorpay order made, not paid yet
    -- pending: payment authorised, waiting for capture / webhook
    -- paid: verified by the server (post-delivery) or order delivered (simulated checkout tip)
    -- collected: cash checkout tip collected at delivery
    -- awaiting_delivery: checkout tip on an order not delivered yet
    -- failed / cancelled (superseded by a newer attempt) / void (order cancelled)
    -- refund_required: money arrived for an attempt after another tip was already paid
    status TEXT NOT NULL CHECK (status IN ('created', 'pending', 'paid', 'collected', 'awaiting_delivery',
                                           'failed', 'cancelled', 'void', 'refund_required')),
    transaction_mode TEXT NOT NULL CHECK (transaction_mode IN ('test', 'live', 'cash', 'simulated')),
    gateway TEXT NOT NULL DEFAULT 'none' CHECK (gateway IN ('razorpay', 'cash', 'none')),
    razorpay_order_id TEXT UNIQUE,
    razorpay_payment_id TEXT UNIQUE,
    failure_reason TEXT,
    verified_by TEXT,            -- 'checkout_verify' | 'webhook' | 'delivery'
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    paid_at TIMESTAMPTZ,
    -- Razorpay Live Mode needs separate approval: refuse it in the database.
    CONSTRAINT tips_no_live_mode CHECK (transaction_mode <> 'live'),
    CONSTRAINT tips_mode_matches_kind CHECK (
        (kind = 'post_delivery' AND gateway = 'razorpay' AND transaction_mode IN ('test', 'live'))
        OR (kind = 'checkout' AND gateway IN ('cash', 'none') AND transaction_mode IN ('cash', 'simulated')))
);
CREATE UNIQUE INDEX IF NOT EXISTS tips_one_checkout_per_order ON public.tips (order_id) WHERE kind = 'checkout';
CREATE UNIQUE INDEX IF NOT EXISTS tips_one_paid_post_delivery ON public.tips (order_id)
    WHERE kind = 'post_delivery' AND status = 'paid';
CREATE UNIQUE INDEX IF NOT EXISTS tips_one_open_post_delivery ON public.tips (order_id)
    WHERE kind = 'post_delivery' AND status IN ('created', 'pending');
CREATE INDEX IF NOT EXISTS tips_rider_idx ON public.tips (rider_id, created_at DESC);
CREATE INDEX IF NOT EXISTS tips_customer_idx ON public.tips (customer_id, created_at DESC);

CREATE TABLE IF NOT EXISTS public.rider_earnings_ledger (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    rider_id UUID NOT NULL REFERENCES public.delivery_partners(id) ON DELETE RESTRICT,
    order_id UUID REFERENCES public.orders(id) ON DELETE RESTRICT,
    tip_id UUID UNIQUE REFERENCES public.tips(id) ON DELETE RESTRICT,
    entry_type TEXT NOT NULL CHECK (entry_type IN ('checkout_tip', 'post_delivery_tip')),
    amount_paise INT NOT NULL CHECK (amount_paise > 0),
    transaction_mode TEXT NOT NULL CHECK (transaction_mode IN ('test', 'live', 'cash', 'simulated')),
    -- false for Razorpay Test Mode and simulated checkout payments.
    is_real_money BOOLEAN NOT NULL,
    -- Payouts are not implemented. Nothing in the system sets another value.
    payout_status TEXT NOT NULL DEFAULT 'not_paid_out' CHECK (payout_status = 'not_paid_out'),
    note TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT ledger_real_money_rule CHECK (is_real_money = (transaction_mode IN ('live', 'cash')))
);
CREATE INDEX IF NOT EXISTS ledger_rider_idx ON public.rider_earnings_ledger (rider_id, created_at DESC);

CREATE TABLE IF NOT EXISTS public.payment_events (
    event_id TEXT PRIMARY KEY,           -- Razorpay x-razorpay-event-id
    event TEXT NOT NULL,
    razorpay_order_id TEXT,
    razorpay_payment_id TEXT,
    payload JSONB NOT NULL,
    result TEXT,
    received_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- The ledger is append-only, even for the service role's SQL.
CREATE OR REPLACE FUNCTION public.qb_ledger_append_only()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'LEDGER_APPEND_ONLY' USING DETAIL = 'Earnings ledger entries cannot be changed or deleted.';
END;
$$;
DROP TRIGGER IF EXISTS qb_ledger_append_only ON public.rider_earnings_ledger;
CREATE TRIGGER qb_ledger_append_only BEFORE UPDATE OR DELETE ON public.rider_earnings_ledger
    FOR EACH ROW EXECUTE FUNCTION public.qb_ledger_append_only();

-- ---------------------------------------------------------------------------
-- 3. Row level security: read own rows only; no direct writes
-- ---------------------------------------------------------------------------
ALTER TABLE public.tips ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.rider_earnings_ledger ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.payment_events ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.tips, public.rider_earnings_ledger, public.payment_events FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.tips, public.rider_earnings_ledger TO authenticated;
GRANT SELECT ON public.payment_events TO authenticated;
GRANT ALL ON public.tips, public.rider_earnings_ledger, public.payment_events TO service_role;

DROP POLICY IF EXISTS tips_read ON public.tips;
CREATE POLICY tips_read ON public.tips FOR SELECT TO authenticated
    USING (customer_id = auth.uid()
           OR (rider_id IS NOT NULL AND rider_id = public.current_rider_id())
           OR public.is_order_staff());

DROP POLICY IF EXISTS ledger_read ON public.rider_earnings_ledger;
CREATE POLICY ledger_read ON public.rider_earnings_ledger FOR SELECT TO authenticated
    USING (rider_id = public.current_rider_id() OR public.is_order_staff());

DROP POLICY IF EXISTS payment_events_staff ON public.payment_events;
CREATE POLICY payment_events_staff ON public.payment_events FOR SELECT TO authenticated
    USING (public.is_order_staff());

-- ---------------------------------------------------------------------------
-- 4. Checkout tip: saved by place_order, settled when the order ends
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.place_order(p_order JSONB, p_items JSONB)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    v_res JSONB;
    v_tip NUMERIC;
    v_id UUID;
BEGIN
    PERFORM public.qb_require_customer();
    v_tip := 0;
    IF COALESCE(p_order->>'tip_amount', '') <> '' THEN
        IF (p_order->>'tip_amount') !~ '^[0-9]+(\.0+)?$' THEN
            RAISE EXCEPTION 'INVALID_TIP' USING DETAIL = 'Tips are whole rupees from 0 to 500.';
        END IF;
        v_tip := (p_order->>'tip_amount')::NUMERIC;
        IF v_tip < 0 OR v_tip > 500 THEN
            RAISE EXCEPTION 'INVALID_TIP' USING DETAIL = 'Tips are whole rupees from 0 to 500.';
        END IF;
    END IF;

    PERFORM set_config('qb.order_write', 'on', true);
    -- The owner is always the signed-in user, never a client-supplied id.
    v_res := public.qb_place_order_impl(p_order - 'user_id' - 'tip_amount', p_items);
    v_id := (v_res->>'id')::UUID;

    IF v_tip > 0 THEN
        UPDATE public.orders SET tip_amount = v_tip WHERE id = v_id;
        INSERT INTO public.tips (order_id, customer_id, kind, amount_paise, status, transaction_mode, gateway)
        SELECT o.id, o.user_id, 'checkout', (v_tip * 100)::INT, 'awaiting_delivery',
               CASE WHEN o.payment_method = 'cod' THEN 'cash' ELSE 'simulated' END,
               CASE WHEN o.payment_method = 'cod' THEN 'cash' ELSE 'none' END
          FROM public.orders o WHERE o.id = v_id;
        v_res := v_res || jsonb_build_object('tip_amount', v_tip);
    END IF;
    RETURN v_res;
END;
$$;
REVOKE ALL ON FUNCTION public.place_order(JSONB, JSONB) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.place_order(JSONB, JSONB) TO authenticated;

-- Delivered: the checkout tip goes to the rider who delivered it (ledger).
-- Cancelled: the checkout tip is void. Runs once per transition.
CREATE OR REPLACE FUNCTION public.qb_settle_checkout_tip()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    t public.tips%ROWTYPE;
BEGIN
    IF NEW.order_status IS NOT DISTINCT FROM OLD.order_status THEN
        RETURN NEW;
    END IF;
    SELECT * INTO t FROM public.tips
     WHERE order_id = NEW.id AND kind = 'checkout' AND status = 'awaiting_delivery' FOR UPDATE;
    IF NOT FOUND THEN
        RETURN NEW;
    END IF;

    IF NEW.order_status::TEXT = 'delivered' AND NEW.rider_id IS NOT NULL THEN
        UPDATE public.tips
           SET status = CASE WHEN t.transaction_mode = 'cash' THEN 'collected' ELSE 'paid' END,
               rider_id = NEW.rider_id, paid_at = NOW(), updated_at = NOW(), verified_by = 'delivery'
         WHERE id = t.id;
        INSERT INTO public.rider_earnings_ledger (rider_id, order_id, tip_id, entry_type, amount_paise,
                                                  transaction_mode, is_real_money, note)
        VALUES (NEW.rider_id, NEW.id, t.id, 'checkout_tip', t.amount_paise, t.transaction_mode,
                t.transaction_mode = 'cash',
                CASE WHEN t.transaction_mode = 'cash'
                     THEN 'Cash tip collected with the order'
                     ELSE 'Checkout tip on an online order (simulated checkout payment, not real money)' END)
        ON CONFLICT (tip_id) DO NOTHING;
    ELSIF NEW.order_status::TEXT = 'cancelled' THEN
        UPDATE public.tips SET status = 'void', updated_at = NOW() WHERE id = t.id;
    END IF;
    RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS qb_settle_checkout_tip ON public.orders;
CREATE TRIGGER qb_settle_checkout_tip AFTER UPDATE OF order_status ON public.orders
    FOR EACH ROW EXECUTE FUNCTION public.qb_settle_checkout_tip();

-- ---------------------------------------------------------------------------
-- 5. Post-delivery tips (Razorpay). Rules:
--    the order's owner, delivered, a rider delivered it, within 48 hours of
--    delivery, ₹1-₹500 whole rupees, at most one paid tip per order.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.qb_post_delivery_tip_check(p_customer UUID, p_order_id UUID)
RETURNS JSONB
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    o public.orders%ROWTYPE;
BEGIN
    SELECT * INTO o FROM public.orders WHERE id = p_order_id;
    IF NOT FOUND OR p_customer IS NULL OR o.user_id IS DISTINCT FROM p_customer THEN
        RETURN jsonb_build_object('eligible', false, 'code', 'NOT_YOUR_ORDER');
    END IF;
    IF o.order_status::TEXT <> 'delivered' OR o.delivered_at IS NULL THEN
        RETURN jsonb_build_object('eligible', false, 'code', 'TIP_NOT_ALLOWED',
                                  'reason', 'You can tip after the order is delivered.');
    END IF;
    IF o.rider_id IS NULL THEN
        RETURN jsonb_build_object('eligible', false, 'code', 'TIP_NOT_ALLOWED',
                                  'reason', 'No delivery partner is linked to this order.');
    END IF;
    IF NOW() > o.delivered_at + INTERVAL '48 hours' THEN
        RETURN jsonb_build_object('eligible', false, 'code', 'TIP_WINDOW_CLOSED',
                                  'reason', 'Tips can be added within 48 hours of delivery.');
    END IF;
    IF EXISTS (SELECT 1 FROM public.tips WHERE order_id = o.id AND kind = 'post_delivery' AND status = 'paid') THEN
        RETURN jsonb_build_object('eligible', false, 'code', 'TIP_ALREADY_PAID',
                                  'reason', 'You have already tipped for this order.');
    END IF;
    RETURN jsonb_build_object('eligible', true, 'rider_id', o.rider_id,
                              'window_ends_at', o.delivered_at + INTERVAL '48 hours');
END;
$$;

-- Step 1 (Edge Function create_tip_order, after it verified the user's JWT):
-- open a tip attempt. An earlier unpaid attempt is superseded.
CREATE OR REPLACE FUNCTION public.qb_tip_prepare(p_customer UUID, p_order_id UUID, p_amount_rupees INT, p_mode TEXT)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    v_check JSONB;
    v_open public.tips%ROWTYPE;
    v_id UUID;
BEGIN
    IF p_mode IS DISTINCT FROM 'test' THEN
        RAISE EXCEPTION 'LIVE_MODE_DISABLED' USING DETAIL = 'Only Razorpay Test Mode is enabled.';
    END IF;
    IF p_amount_rupees IS NULL OR p_amount_rupees < 1 OR p_amount_rupees > 500 THEN
        RAISE EXCEPTION 'INVALID_TIP' USING DETAIL = 'Tips are whole rupees from 1 to 500.';
    END IF;
    -- Serialise attempts for this order.
    PERFORM 1 FROM public.orders WHERE id = p_order_id FOR UPDATE;
    v_check := public.qb_post_delivery_tip_check(p_customer, p_order_id);
    IF NOT (v_check->>'eligible')::BOOLEAN THEN
        RAISE EXCEPTION '%', v_check->>'code' USING DETAIL = COALESCE(v_check->>'reason', '');
    END IF;

    SELECT * INTO v_open FROM public.tips
     WHERE order_id = p_order_id AND kind = 'post_delivery' AND status IN ('created', 'pending') FOR UPDATE;
    IF FOUND THEN
        IF v_open.status = 'pending' THEN
            RAISE EXCEPTION 'TIP_PAYMENT_PENDING'
                USING DETAIL = 'Your last tip payment is still being confirmed. Please wait a moment.';
        END IF;
        UPDATE public.tips SET status = 'cancelled', failure_reason = 'Superseded by a new attempt', updated_at = NOW()
         WHERE id = v_open.id;
    END IF;

    INSERT INTO public.tips (order_id, customer_id, rider_id, kind, amount_paise, status, transaction_mode, gateway)
    VALUES (p_order_id, p_customer, (v_check->>'rider_id')::UUID, 'post_delivery', p_amount_rupees * 100,
            'created', p_mode, 'razorpay')
    RETURNING id INTO v_id;
    RETURN jsonb_build_object('tip_id', v_id, 'amount_paise', p_amount_rupees * 100, 'transaction_mode', p_mode);
END;
$$;

-- Step 2: remember the Razorpay order created for the attempt.
CREATE OR REPLACE FUNCTION public.qb_tip_attach_gateway_order(p_tip_id UUID, p_razorpay_order_id TEXT)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    UPDATE public.tips SET razorpay_order_id = p_razorpay_order_id, updated_at = NOW()
     WHERE id = p_tip_id AND kind = 'post_delivery' AND status = 'created' AND razorpay_order_id IS NULL;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'TIP_NOT_FOUND';
    END IF;
END;
$$;

-- Step 3 (verify_tip_payment after the signature AND Razorpay's own payment
-- record were checked, or the signed webhook): mark the tip paid and credit
-- the rider. Idempotent: a second call for the same payment changes nothing.
CREATE OR REPLACE FUNCTION public.qb_tip_mark_paid(
    p_razorpay_order_id TEXT, p_razorpay_payment_id TEXT, p_amount_paise INT, p_mode TEXT, p_source TEXT)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    t public.tips%ROWTYPE;
BEGIN
    SELECT * INTO t FROM public.tips WHERE razorpay_order_id = p_razorpay_order_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'TIP_NOT_FOUND';
    END IF;
    IF t.status IN ('paid', 'refund_required') THEN
        IF t.razorpay_payment_id IS DISTINCT FROM p_razorpay_payment_id THEN
            RETURN jsonb_build_object('tip_id', t.id, 'status', t.status, 'duplicate', true,
                                      'note', 'A different payment was already recorded for this tip.');
        END IF;
        RETURN jsonb_build_object('tip_id', t.id, 'status', t.status, 'already_processed', true);
    END IF;
    IF p_amount_paise IS DISTINCT FROM t.amount_paise THEN
        RAISE EXCEPTION 'TIP_AMOUNT_MISMATCH';
    END IF;
    IF p_mode IS DISTINCT FROM t.transaction_mode THEN
        RAISE EXCEPTION 'TIP_MODE_MISMATCH';
    END IF;

    -- Money arrived for an attempt while another tip for the order is already paid.
    IF EXISTS (SELECT 1 FROM public.tips WHERE order_id = t.order_id AND kind = 'post_delivery'
                                           AND status = 'paid' AND id <> t.id) THEN
        UPDATE public.tips SET status = 'refund_required', razorpay_payment_id = p_razorpay_payment_id,
               failure_reason = 'Order already has a paid tip: refund this payment', verified_by = p_source,
               updated_at = NOW()
         WHERE id = t.id;
        RETURN jsonb_build_object('tip_id', t.id, 'status', 'refund_required');
    END IF;

    UPDATE public.tips SET status = 'paid', razorpay_payment_id = p_razorpay_payment_id, paid_at = NOW(),
           failure_reason = NULL, verified_by = p_source, updated_at = NOW()
     WHERE id = t.id;
    INSERT INTO public.rider_earnings_ledger (rider_id, order_id, tip_id, entry_type, amount_paise,
                                              transaction_mode, is_real_money, note)
    VALUES (t.rider_id, t.order_id, t.id, 'post_delivery_tip', t.amount_paise, t.transaction_mode,
            t.transaction_mode = 'live',
            CASE WHEN t.transaction_mode = 'test' THEN 'Razorpay TEST MODE tip: not real money' ELSE NULL END)
    ON CONFLICT (tip_id) DO NOTHING;
    RETURN jsonb_build_object('tip_id', t.id, 'status', 'paid');
END;
$$;

CREATE OR REPLACE FUNCTION public.qb_tip_mark_pending(p_razorpay_order_id TEXT, p_razorpay_payment_id TEXT)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    t public.tips%ROWTYPE;
BEGIN
    SELECT * INTO t FROM public.tips WHERE razorpay_order_id = p_razorpay_order_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'TIP_NOT_FOUND'; END IF;
    IF t.status IN ('created', 'cancelled', 'failed') THEN
        UPDATE public.tips SET status = 'pending', razorpay_payment_id = p_razorpay_payment_id, updated_at = NOW()
         WHERE id = t.id
           AND NOT EXISTS (SELECT 1 FROM public.tips o WHERE o.order_id = t.order_id AND o.kind = 'post_delivery'
                                                         AND o.status IN ('created', 'pending') AND o.id <> t.id);
    END IF;
    SELECT * INTO t FROM public.tips WHERE id = t.id;
    RETURN jsonb_build_object('tip_id', t.id, 'status', t.status);
END;
$$;

CREATE OR REPLACE FUNCTION public.qb_tip_mark_failed(p_razorpay_order_id TEXT, p_razorpay_payment_id TEXT, p_reason TEXT)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    t public.tips%ROWTYPE;
BEGIN
    SELECT * INTO t FROM public.tips WHERE razorpay_order_id = p_razorpay_order_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'TIP_NOT_FOUND'; END IF;
    -- A failed attempt never undoes a successful one.
    IF t.status IN ('created', 'pending') THEN
        UPDATE public.tips SET status = 'failed', failure_reason = LEFT(COALESCE(p_reason, 'Payment failed'), 300),
               razorpay_payment_id = COALESCE(razorpay_payment_id, p_razorpay_payment_id), updated_at = NOW()
         WHERE id = t.id;
    END IF;
    SELECT * INTO t FROM public.tips WHERE id = t.id;
    RETURN jsonb_build_object('tip_id', t.id, 'status', t.status);
END;
$$;

-- Webhook de-duplication: TRUE the first time an event id is seen.
CREATE OR REPLACE FUNCTION public.qb_payment_event_first_seen(
    p_event_id TEXT, p_event TEXT, p_order TEXT, p_payment TEXT, p_payload JSONB)
RETURNS BOOLEAN
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    INSERT INTO public.payment_events (event_id, event, razorpay_order_id, razorpay_payment_id, payload)
    VALUES (p_event_id, p_event, p_order, p_payment, p_payload)
    ON CONFLICT (event_id) DO NOTHING;
    RETURN FOUND;
END;
$$;

CREATE OR REPLACE FUNCTION public.qb_payment_event_result(p_event_id TEXT, p_result TEXT)
RETURNS VOID
LANGUAGE sql SECURITY DEFINER SET search_path = public
AS $$
    UPDATE public.payment_events SET result = LEFT(p_result, 500) WHERE event_id = p_event_id;
$$;

-- Only the Edge Functions (service_role) may move money records.
DO $$
DECLARE f TEXT;
BEGIN
    FOREACH f IN ARRAY ARRAY[
        'public.qb_post_delivery_tip_check(UUID, UUID)',
        'public.qb_tip_prepare(UUID, UUID, INT, TEXT)',
        'public.qb_tip_attach_gateway_order(UUID, TEXT)',
        'public.qb_tip_mark_paid(TEXT, TEXT, INT, TEXT, TEXT)',
        'public.qb_tip_mark_pending(TEXT, TEXT)',
        'public.qb_tip_mark_failed(TEXT, TEXT, TEXT)',
        'public.qb_payment_event_first_seen(TEXT, TEXT, TEXT, TEXT, JSONB)',
        'public.qb_payment_event_result(TEXT, TEXT)',
        'public.qb_settle_checkout_tip()',
        'public.qb_ledger_append_only()'
    ] LOOP
        EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', f);
        EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', f);
    END LOOP;
END $$;

-- ---------------------------------------------------------------------------
-- 6. What the apps read
-- ---------------------------------------------------------------------------
-- Customer: tip state for one of their orders.
CREATE OR REPLACE FUNCTION public.my_order_tip(p_order_id UUID)
RETURNS JSONB
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    v_check JSONB;
    v_post JSONB;
    v_checkout JSONB;
BEGIN
    IF auth.uid() IS NULL THEN RAISE EXCEPTION 'SIGN_IN_REQUIRED'; END IF;
    IF NOT EXISTS (SELECT 1 FROM public.orders WHERE id = p_order_id AND user_id = auth.uid()) THEN
        RAISE EXCEPTION 'NOT_YOUR_ORDER';
    END IF;
    v_check := public.qb_post_delivery_tip_check(auth.uid(), p_order_id);
    SELECT jsonb_build_object('amount', amount_paise / 100.0, 'status', status, 'transaction_mode', transaction_mode,
                              'paid_at', paid_at, 'razorpay_order_id', razorpay_order_id)
      INTO v_post FROM public.tips
     WHERE order_id = p_order_id AND kind = 'post_delivery'
     ORDER BY (status = 'paid') DESC, created_at DESC LIMIT 1;
    SELECT jsonb_build_object('amount', amount_paise / 100.0, 'status', status, 'transaction_mode', transaction_mode)
      INTO v_checkout FROM public.tips WHERE order_id = p_order_id AND kind = 'checkout';
    RETURN jsonb_build_object(
        'eligible', (v_check->>'eligible')::BOOLEAN,
        'code', v_check->>'code',
        'reason', v_check->>'reason',
        'window_ends_at', v_check->>'window_ends_at',
        'post_delivery_tip', v_post,
        'checkout_tip', v_checkout);
END;
$$;
REVOKE ALL ON FUNCTION public.my_order_tip(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.my_order_tip(UUID) TO authenticated;

-- Rider: earnings ledger (tips), with real money and test money kept apart.
CREATE OR REPLACE FUNCTION public.my_rider_earnings()
RETURNS JSONB
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    v_rider UUID := public.current_rider_id();
BEGIN
    IF v_rider IS NULL THEN RAISE EXCEPTION 'NOT_A_RIDER'; END IF;
    RETURN jsonb_build_object(
        'real_money_total', COALESCE((SELECT SUM(amount_paise) FROM public.rider_earnings_ledger
                                       WHERE rider_id = v_rider AND is_real_money), 0) / 100.0,
        'not_real_money_total', COALESCE((SELECT SUM(amount_paise) FROM public.rider_earnings_ledger
                                           WHERE rider_id = v_rider AND NOT is_real_money), 0) / 100.0,
        'paid_out_total', 0,
        'payouts_enabled', false,
        'entries', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                       'id', l.id, 'order_number', o.order_number, 'entry_type', l.entry_type,
                       'amount', l.amount_paise / 100.0, 'transaction_mode', l.transaction_mode,
                       'is_real_money', l.is_real_money, 'payout_status', l.payout_status,
                       'note', l.note, 'created_at', l.created_at) ORDER BY l.created_at DESC)
              FROM (SELECT * FROM public.rider_earnings_ledger WHERE rider_id = v_rider
                    ORDER BY created_at DESC LIMIT 100) l
              LEFT JOIN public.orders o ON o.id = l.order_id), '[]'::JSONB));
END;
$$;
REVOKE ALL ON FUNCTION public.my_rider_earnings() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.my_rider_earnings() TO authenticated;

-- Staff: every tip with its order and rider (customer id only, no names).
CREATE OR REPLACE VIEW public.admin_tips WITH (security_barrier = true) AS
SELECT t.id, t.kind, t.amount_paise / 100.0 AS amount, t.status, t.transaction_mode, t.gateway,
       t.transaction_mode IN ('live', 'cash') AS is_real_money,
       t.razorpay_order_id, t.razorpay_payment_id, t.failure_reason, t.verified_by,
       t.created_at, t.paid_at, o.order_number, t.order_id, t.rider_id, dp.name AS rider_name
  FROM public.tips t
  JOIN public.orders o ON o.id = t.order_id
  LEFT JOIN public.delivery_partners dp ON dp.id = t.rider_id
 WHERE public.is_order_staff();
REVOKE ALL ON public.admin_tips FROM PUBLIC, anon;
GRANT SELECT ON public.admin_tips TO authenticated;

-- Live updates for the tip card and the rider's earnings.
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime') THEN
        IF NOT EXISTS (SELECT 1 FROM pg_publication_tables WHERE pubname = 'supabase_realtime' AND tablename = 'tips') THEN
            ALTER PUBLICATION supabase_realtime ADD TABLE public.tips;
        END IF;
        IF NOT EXISTS (SELECT 1 FROM pg_publication_tables WHERE pubname = 'supabase_realtime'
                                                            AND tablename = 'rider_earnings_ledger') THEN
            ALTER PUBLICATION supabase_realtime ADD TABLE public.rider_earnings_ledger;
        END IF;
    END IF;
END $$;
