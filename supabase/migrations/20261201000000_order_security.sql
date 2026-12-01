-- ============================================================================
-- QUICK BASKET: Phase 0 - Order security
--
-- Before: anyone with the public app key could read every order (addresses,
-- delivery OTPs, phone numbers), insert or edit any order (totals, payment
-- status, OTP), read and edit every rider, and complete another rider's
-- delivery. The rider "OTP-free" view exposed all orders to anyone.
--
-- After:
--   * Customers read only their own orders, and can only cancel them through
--     cancel_my_order() (placed/confirmed, within 60 s, as in the app).
--   * Riders are linked to their Supabase login (link_rider_account) and can
--     read / act only on orders assigned to them, through functions.
--   * Staff manage orders according to their role.
--   * Totals, payment method/status, delivery OTP, owner and address cannot be
--     changed by any client; only the server functions may.
--   * Order status history is written by the database itself.
--   * Placing an order requires a signed-in customer.
--
-- Every policy on orders, order_items, order_status_history and
-- delivery_partners is replaced (including any added from the dashboard).
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 0. Who is who
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.is_order_staff()
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
    SELECT EXISTS (
        SELECT 1 FROM public.user_roles ur
        WHERE ur.user_id = auth.uid()
          AND ur.role IN ('super_admin', 'store_manager', 'delivery_manager', 'order_picker', 'customer_support')
    );
$$;

-- The delivery partner record linked to the signed-in user, if any.
CREATE OR REPLACE FUNCTION public.current_rider_id()
RETURNS UUID
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
    SELECT dp.id FROM public.delivery_partners dp
    WHERE auth.uid() IS NOT NULL AND dp.user_id = auth.uid()
    ORDER BY dp.created_at LIMIT 1;
$$;

-- Owner, staff, or the rider assigned to the order.
CREATE OR REPLACE FUNCTION public.can_view_order(p_order_id UUID)
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
    SELECT EXISTS (
        SELECT 1 FROM public.orders o
        WHERE o.id = p_order_id
          AND auth.uid() IS NOT NULL
          AND (o.user_id = auth.uid()
               OR public.is_order_staff()
               OR (o.rider_id IS NOT NULL AND o.rider_id = public.current_rider_id()))
    );
$$;

REVOKE ALL ON FUNCTION public.is_order_staff() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.current_rider_id() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.can_view_order(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_order_staff() TO authenticated;
GRANT EXECUTE ON FUNCTION public.current_rider_id() TO authenticated;
GRANT EXECUTE ON FUNCTION public.can_view_order(UUID) TO authenticated;

CREATE INDEX IF NOT EXISTS idx_delivery_partners_user ON public.delivery_partners (user_id);
CREATE INDEX IF NOT EXISTS idx_orders_user ON public.orders (user_id);
CREATE INDEX IF NOT EXISTS idx_orders_rider ON public.orders (rider_id);

-- ---------------------------------------------------------------------------
-- 1. Replace every policy on the order and rider tables
-- ---------------------------------------------------------------------------
DO $$
DECLARE pol RECORD;
BEGIN
    FOR pol IN
        SELECT policyname, tablename FROM pg_policies
        WHERE schemaname = 'public'
          AND tablename IN ('orders', 'order_items', 'order_status_history', 'delivery_partners')
    LOOP
        EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', pol.policyname, pol.tablename);
    END LOOP;
END $$;

ALTER TABLE public.orders ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.order_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.order_status_history ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.delivery_partners ENABLE ROW LEVEL SECURITY;

-- orders: customers read their own; staff read and edit all. Riders read
-- through rider_orders_view (no delivery OTP) and act through functions.
-- No INSERT / DELETE policy: orders are created only by place_order().
CREATE POLICY "Customers read own orders" ON public.orders
    FOR SELECT TO authenticated USING (user_id = auth.uid());
CREATE POLICY "Staff read all orders" ON public.orders
    FOR SELECT TO authenticated USING (public.is_order_staff());
CREATE POLICY "Staff update orders" ON public.orders
    FOR UPDATE TO authenticated USING (public.is_order_staff()) WITH CHECK (public.is_order_staff());

-- order_items / order_status_history: whoever may see the order. Written only
-- by database functions.
CREATE POLICY "Order participants read items" ON public.order_items
    FOR SELECT TO authenticated USING (public.can_view_order(order_id));
CREATE POLICY "Order participants read status history" ON public.order_status_history
    FOR SELECT TO authenticated USING (public.can_view_order(order_id));

-- delivery_partners: staff manage all; a rider reads only their own record.
-- Riders change their own status only through set_rider_status().
CREATE POLICY "Staff read riders" ON public.delivery_partners
    FOR SELECT TO authenticated USING (public.is_order_staff());
CREATE POLICY "Rider reads own record" ON public.delivery_partners
    FOR SELECT TO authenticated USING (user_id IS NOT NULL AND user_id = auth.uid());
CREATE POLICY "Staff add riders" ON public.delivery_partners
    FOR INSERT TO authenticated WITH CHECK (public.is_order_staff());
CREATE POLICY "Staff update riders" ON public.delivery_partners
    FOR UPDATE TO authenticated USING (public.is_order_staff()) WITH CHECK (public.is_order_staff());

-- ---------------------------------------------------------------------------
-- 2. Protected order columns
--    Server functions set qb.order_write; the SQL editor / Edge Functions run
--    as postgres / service_role. Anything else (staff included) cannot change
--    totals, owner, address, payment method, OTP, or mark a payment captured.
-- ---------------------------------------------------------------------------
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
       OR NEW.payment_method IS DISTINCT FROM OLD.payment_method
       OR NEW.delivery_otp IS DISTINCT FROM OLD.delivery_otp
       OR NEW.otp_attempts IS DISTINCT FROM OLD.otp_attempts
       OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
        RAISE EXCEPTION 'ORDER_FIELD_PROTECTED'
            USING DETAIL = 'Totals, owner, address, payment method and delivery OTP cannot be edited.';
    END IF;

    -- Staff may only mark a payment refunded (cancellations). Captured / failed
    -- come from the payment server.
    IF NEW.payment_status IS DISTINCT FROM OLD.payment_status
       AND NEW.payment_status::TEXT <> 'refunded' THEN
        RAISE EXCEPTION 'ORDER_FIELD_PROTECTED'
            USING DETAIL = 'Payment status is set by the payment server.';
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS qb_guard_order_columns ON public.orders;
CREATE TRIGGER qb_guard_order_columns
    BEFORE UPDATE ON public.orders
    FOR EACH ROW EXECUTE FUNCTION public.qb_guard_order_columns();

-- ---------------------------------------------------------------------------
-- 3. Status history is written by the database on every status change
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.qb_log_order_status()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    IF TG_OP = 'UPDATE' AND NEW.order_status IS NOT DISTINCT FROM OLD.order_status THEN
        RETURN NEW;
    END IF;
    INSERT INTO public.order_status_history (order_id, previous_status, new_status, status, changed_by, notes)
    VALUES (
        NEW.id,
        CASE WHEN TG_OP = 'UPDATE' THEN OLD.order_status END,
        NEW.order_status,
        NEW.order_status::TEXT,
        (SELECT p.id FROM public.profiles p WHERE p.id = auth.uid()),
        COALESCE(NULLIF(current_setting('qb.status_note', true), ''),
                 CASE WHEN NEW.order_status::TEXT = 'cancelled' THEN NEW.cancellation_reason END)
    );
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.qb_log_order_status() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.qb_guard_order_columns() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS qb_log_order_status ON public.orders;
CREATE TRIGGER qb_log_order_status
    AFTER INSERT OR UPDATE OF order_status ON public.orders
    FOR EACH ROW EXECUTE FUNCTION public.qb_log_order_status();

-- ---------------------------------------------------------------------------
-- 4. Rider-safe order view: only the caller's assigned orders (staff: all),
--    never the delivery OTP.
-- ---------------------------------------------------------------------------
DROP VIEW IF EXISTS public.rider_orders_view;
CREATE VIEW public.rider_orders_view WITH (security_barrier = true) AS
SELECT
    id, order_number, user_id, store_id, address_id, item_total, discount_amount,
    delivery_fee, taxes, grand_total, payment_method, payment_status, order_status,
    delivery_instructions, created_at, updated_at, cancelled_by, cancellation_reason,
    cancelled_at, refund_status, rider_id, rider_name, rider_phone, rider_vehicle,
    delivery_stage, assigned_at, picked_up_at, delivered_at, otp_attempts, otp_expires_at
    -- delivery_otp is deliberately not selected
FROM public.orders
WHERE auth.uid() IS NOT NULL
  AND ((rider_id IS NOT NULL AND rider_id = public.current_rider_id()) OR public.is_order_staff());

REVOKE ALL ON public.rider_orders_view FROM PUBLIC, anon;
GRANT SELECT ON public.rider_orders_view TO authenticated;

-- ---------------------------------------------------------------------------
-- 5. Placing an order needs a signed-in customer
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.qb_require_customer()
RETURNS VOID
LANGUAGE plpgsql SET search_path = public
AS $$
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'SIGN_IN_REQUIRED' USING DETAIL = 'Sign in to place an order.';
    END IF;
END;
$$;

DO $$
BEGIN
    -- Wrap place_order so the existing (tested) body stays as it is.
    IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'qb_place_order_impl') THEN
        ALTER FUNCTION public.place_order(JSONB, JSONB) RENAME TO qb_place_order_impl;
    END IF;
END $$;
REVOKE ALL ON FUNCTION public.qb_place_order_impl(JSONB, JSONB) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.place_order(p_order JSONB, p_items JSONB)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    PERFORM public.qb_require_customer();
    PERFORM set_config('qb.order_write', 'on', true);
    -- The owner is always the signed-in user, never a client-supplied id.
    RETURN public.qb_place_order_impl(p_order - 'user_id', p_items);
END;
$$;
REVOKE ALL ON FUNCTION public.place_order(JSONB, JSONB) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.place_order(JSONB, JSONB) TO authenticated;

-- ---------------------------------------------------------------------------
-- 6. Customer: cancel own order (same rule as the app: placed/confirmed and
--    within 60 s of placing it; 15 s grace for clock differences).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.cancel_my_order(p_order_id UUID, p_reason TEXT DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    o public.orders%ROWTYPE;
BEGIN
    IF auth.uid() IS NULL THEN RAISE EXCEPTION 'SIGN_IN_REQUIRED'; END IF;
    SELECT * INTO o FROM public.orders WHERE id = p_order_id FOR UPDATE;
    IF NOT FOUND OR o.user_id IS DISTINCT FROM auth.uid() THEN
        RAISE EXCEPTION 'NOT_YOUR_ORDER';
    END IF;
    IF o.order_status::TEXT = 'cancelled' THEN
        RETURN to_jsonb(o);  -- already cancelled: nothing to do
    END IF;
    IF o.order_status::TEXT NOT IN ('placed', 'confirmed') OR clock_timestamp() - o.created_at > INTERVAL '75 seconds' THEN
        RAISE EXCEPTION 'CANCEL_WINDOW_CLOSED'
            USING DETAIL = 'Orders can be cancelled within 60 seconds of placing them. Contact support for help.';
    END IF;

    PERFORM set_config('qb.order_write', 'on', true);
    PERFORM set_config('qb.status_note', COALESCE(NULLIF(TRIM(p_reason), ''), 'Cancelled by customer'), true);
    UPDATE public.orders SET
        order_status = 'cancelled',
        cancelled_by = 'customer',
        cancellation_reason = COALESCE(NULLIF(TRIM(p_reason), ''), 'Cancelled by customer'),
        cancelled_at = NOW(),
        refund_status = CASE WHEN payment_method = 'cod' THEN 'none' ELSE 'initiated' END,
        payment_status = CASE WHEN payment_method = 'cod' THEN payment_status ELSE 'refunded'::payment_status END,
        updated_at = NOW()
    WHERE id = p_order_id
    RETURNING * INTO o;
    RETURN to_jsonb(o) - 'delivery_otp';
END;
$$;
REVOKE ALL ON FUNCTION public.cancel_my_order(UUID, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.cancel_my_order(UUID, TEXT) TO authenticated;

-- ---------------------------------------------------------------------------
-- 7. Rider account linking (after phone OTP sign-in)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.qb_phone10(p TEXT)
RETURNS TEXT LANGUAGE sql IMMUTABLE AS
$$ SELECT RIGHT(regexp_replace(COALESCE(p, ''), '\D', '', 'g'), 10) $$;

-- Before sign-in the app only learns whether a number belongs to a partner
-- (and their first name for the greeting) - not the rest of the record.
CREATE OR REPLACE FUNCTION public.rider_lookup(p_phone TEXT)
RETURNS JSONB
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
    SELECT COALESCE(
        (SELECT jsonb_build_object('registered', true, 'first_name', split_part(dp.name, ' ', 1))
           FROM public.delivery_partners dp
          WHERE public.qb_phone10(dp.phone) = public.qb_phone10(p_phone)
            AND length(public.qb_phone10(p_phone)) = 10
          LIMIT 1),
        jsonb_build_object('registered', false));
$$;
GRANT EXECUTE ON FUNCTION public.rider_lookup(TEXT) TO anon, authenticated;

-- Links the signed-in user (verified phone) to their delivery partner record.
CREATE OR REPLACE FUNCTION public.link_rider_account()
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth
AS $$
DECLARE
    v_phone TEXT;
    dp public.delivery_partners%ROWTYPE;
BEGIN
    IF auth.uid() IS NULL THEN RAISE EXCEPTION 'SIGN_IN_REQUIRED'; END IF;
    SELECT u.phone INTO v_phone FROM auth.users u WHERE u.id = auth.uid();
    IF length(public.qb_phone10(v_phone)) <> 10 THEN
        RAISE EXCEPTION 'NOT_A_RIDER' USING DETAIL = 'Sign in with the mobile number registered as a delivery partner.';
    END IF;

    SELECT * INTO dp FROM public.delivery_partners
     WHERE public.qb_phone10(phone) = public.qb_phone10(v_phone)
     ORDER BY created_at LIMIT 1 FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'NOT_A_RIDER' USING DETAIL = 'This number is not registered as a Quick Basket delivery partner.';
    END IF;
    IF dp.user_id IS NOT NULL AND dp.user_id <> auth.uid() THEN
        RAISE EXCEPTION 'RIDER_ALREADY_LINKED' USING DETAIL = 'This delivery partner is linked to another login. Contact the store.';
    END IF;

    -- delivery_partners.user_id references profiles; make sure one exists.
    INSERT INTO public.profiles (id, full_name, phone_number)
    VALUES (auth.uid(), dp.name, COALESCE(NULLIF(v_phone, ''), 'no-phone-' || auth.uid()::TEXT))
    ON CONFLICT (id) DO NOTHING;

    UPDATE public.delivery_partners SET user_id = auth.uid(), updated_at = NOW()
     WHERE id = dp.id RETURNING * INTO dp;
    INSERT INTO public.user_roles (user_id, role) VALUES (auth.uid(), 'delivery_partner')
    ON CONFLICT (user_id, role) DO NOTHING;
    RETURN to_jsonb(dp);
END;
$$;
REVOKE ALL ON FUNCTION public.link_rider_account() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.link_rider_account() TO authenticated;

-- ---------------------------------------------------------------------------
-- 8. Rider / staff actions on an order
-- ---------------------------------------------------------------------------
-- Locks the order and checks the caller is its assigned rider (or staff).
CREATE OR REPLACE FUNCTION public.qb_lock_order_for_actor(p_order_id UUID, p_allow_staff BOOLEAN DEFAULT true)
RETURNS public.orders
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    o public.orders%ROWTYPE;
    v_rider UUID := public.current_rider_id();
BEGIN
    IF auth.uid() IS NULL THEN RAISE EXCEPTION 'SIGN_IN_REQUIRED'; END IF;
    SELECT * INTO o FROM public.orders WHERE id = p_order_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'ORDER_NOT_FOUND'; END IF;
    IF NOT ((p_allow_staff AND public.is_order_staff())
            OR (v_rider IS NOT NULL AND o.rider_id = v_rider)) THEN
        RAISE EXCEPTION 'NOT_ASSIGNED_TO_YOU' USING DETAIL = 'This order is not assigned to you.';
    END IF;
    RETURN o;
END;
$$;
REVOKE ALL ON FUNCTION public.qb_lock_order_for_actor(UUID, BOOLEAN) FROM PUBLIC, anon, authenticated;

-- Rider progress: accepted -> reached_store -> picked_up -> out_for_delivery
-- -> reached_customer; issue_reported at any point.
CREATE OR REPLACE FUNCTION public.set_delivery_stage(p_order_id UUID, p_stage TEXT, p_note TEXT DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    o public.orders%ROWTYPE;
BEGIN
    o := public.qb_lock_order_for_actor(p_order_id);
    IF p_stage NOT IN ('accepted', 'reached_store', 'picked_up', 'out_for_delivery', 'reached_customer', 'issue_reported') THEN
        RAISE EXCEPTION 'INVALID_STAGE' USING DETAIL = p_stage;
    END IF;
    IF o.order_status::TEXT IN ('cancelled', 'delivered') THEN
        RAISE EXCEPTION 'ORDER_CLOSED' USING DETAIL = 'This order is already ' || o.order_status::TEXT || '.';
    END IF;

    PERFORM set_config('qb.order_write', 'on', true);
    IF p_note IS NOT NULL OR p_stage = 'issue_reported' THEN
        PERFORM set_config('qb.status_note', COALESCE(p_note, 'Rider reported an issue'), true);
    END IF;
    UPDATE public.orders SET
        delivery_stage = p_stage,
        order_status = CASE WHEN p_stage IN ('picked_up', 'out_for_delivery', 'reached_customer')
                            THEN 'out_for_delivery'::order_status ELSE order_status END,
        picked_up_at = CASE WHEN p_stage IN ('picked_up', 'out_for_delivery', 'reached_customer')
                            THEN COALESCE(picked_up_at, NOW()) ELSE picked_up_at END,
        updated_at = NOW()
    WHERE id = p_order_id
    RETURNING * INTO o;

    IF p_stage = 'issue_reported' THEN
        INSERT INTO public.order_status_history (order_id, previous_status, new_status, status, changed_by, notes)
        VALUES (o.id, o.order_status, o.order_status, o.order_status::TEXT,
                (SELECT id FROM public.profiles WHERE id = auth.uid()),
                COALESCE(p_note, 'Rider reported an issue'));
    END IF;
    RETURN to_jsonb(o) - 'delivery_otp';
END;
$$;
REVOKE ALL ON FUNCTION public.set_delivery_stage(UUID, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_delivery_stage(UUID, TEXT, TEXT) TO authenticated;

-- The assigned rider declines, or staff unassign: the order goes back to the
-- store's packed queue and the rider is freed.
CREATE OR REPLACE FUNCTION public.release_order_assignment(p_order_id UUID, p_reason TEXT DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    o public.orders%ROWTYPE;
    v_rider UUID;
BEGIN
    o := public.qb_lock_order_for_actor(p_order_id);
    IF o.order_status::TEXT IN ('cancelled', 'delivered') OR o.picked_up_at IS NOT NULL THEN
        RAISE EXCEPTION 'ORDER_CLOSED' USING DETAIL = 'Picked-up or finished orders cannot be handed back.';
    END IF;
    v_rider := o.rider_id;

    PERFORM set_config('qb.order_write', 'on', true);
    PERFORM set_config('qb.status_note', COALESCE(NULLIF(TRIM(p_reason), ''), 'Delivery partner unassigned'), true);
    UPDATE public.orders SET
        order_status = 'packed', rider_id = NULL, rider_name = NULL, rider_phone = NULL, rider_vehicle = NULL,
        delivery_stage = NULL, assigned_at = NULL, updated_at = NOW()
    WHERE id = p_order_id
    RETURNING * INTO o;

    UPDATE public.delivery_partners SET
        status = CASE WHEN status = 'offline' THEN 'offline' ELSE 'online' END,
        active_order_id = NULL, updated_at = NOW()
    WHERE id = v_rider;
    RETURN to_jsonb(o) - 'delivery_otp';
END;
$$;
REVOKE ALL ON FUNCTION public.release_order_assignment(UUID, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.release_order_assignment(UUID, TEXT) TO authenticated;

-- A rider goes online / offline / busy (staff may set any rider).
CREATE OR REPLACE FUNCTION public.set_rider_status(p_rider_id UUID, p_status TEXT, p_clear_active_order BOOLEAN DEFAULT false)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    dp public.delivery_partners%ROWTYPE;
BEGIN
    IF auth.uid() IS NULL THEN RAISE EXCEPTION 'SIGN_IN_REQUIRED'; END IF;
    IF NOT (public.is_order_staff() OR p_rider_id = public.current_rider_id()) THEN
        RAISE EXCEPTION 'NOT_AUTHORISED' USING DETAIL = 'You can only change your own status.';
    END IF;
    IF p_status NOT IN ('online', 'offline', 'busy') THEN
        RAISE EXCEPTION 'INVALID_STATUS' USING DETAIL = p_status;
    END IF;
    UPDATE public.delivery_partners SET
        status = p_status,
        active_order_id = CASE WHEN p_clear_active_order THEN NULL ELSE active_order_id END,
        updated_at = NOW()
    WHERE id = p_rider_id
    RETURNING * INTO dp;
    IF NOT FOUND THEN RAISE EXCEPTION 'UNKNOWN_RIDER'; END IF;
    RETURN to_jsonb(dp);
END;
$$;
REVOKE ALL ON FUNCTION public.set_rider_status(UUID, TEXT, BOOLEAN) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_rider_status(UUID, TEXT, BOOLEAN) TO authenticated;

-- ---------------------------------------------------------------------------
-- 9. Doorstep OTP: the rider is the signed-in user, never a client-supplied id
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.verify_doorstep_otp(
    p_order_id UUID,
    p_entered_otp TEXT,
    p_rider_id UUID DEFAULT NULL  -- kept for app compatibility; ignored
)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    v_order RECORD;
    v_remaining INT;
    v_rider UUID := public.current_rider_id();
BEGIN
    IF auth.uid() IS NULL OR v_rider IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'Sign in as the delivery partner for this order.');
    END IF;

    SELECT id, order_status, rider_id, delivery_otp, otp_attempts, otp_expires_at
      INTO v_order FROM public.orders WHERE id = p_order_id FOR UPDATE;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'error', 'Order not found');
    END IF;
    IF v_order.rider_id IS DISTINCT FROM v_rider THEN
        RETURN jsonb_build_object('success', false, 'error', 'You are not assigned to this delivery');
    END IF;
    IF v_order.order_status::TEXT = 'delivered' THEN
        RETURN jsonb_build_object('success', false, 'error', 'Order has already been delivered');
    END IF;
    IF v_order.order_status::TEXT = 'cancelled' THEN
        RETURN jsonb_build_object('success', false, 'error', 'Order was cancelled and cannot be delivered');
    END IF;
    IF COALESCE(v_order.otp_attempts, 0) >= 3 THEN
        RETURN jsonb_build_object('success', false, 'locked', true, 'remaining_attempts', 0,
            'error', 'Maximum OTP verification attempts exceeded. Order is locked. Please contact store support.');
    END IF;
    IF v_order.otp_expires_at IS NOT NULL AND NOW() > v_order.otp_expires_at THEN
        RETURN jsonb_build_object('success', false, 'expired', true,
            'error', 'Delivery OTP has expired. Please ask the customer to request support.');
    END IF;

    PERFORM set_config('qb.order_write', 'on', true);
    IF v_order.delivery_otp IS NULL OR TRIM(v_order.delivery_otp) <> TRIM(p_entered_otp) THEN
        v_remaining := 3 - (COALESCE(v_order.otp_attempts, 0) + 1);
        UPDATE public.orders SET otp_attempts = COALESCE(otp_attempts, 0) + 1, updated_at = NOW()
         WHERE id = p_order_id;
        RETURN jsonb_build_object('success', false, 'remaining_attempts', GREATEST(v_remaining, 0),
            'locked', (v_remaining <= 0),
            'error', CASE WHEN v_remaining > 0
                          THEN 'Incorrect OTP. ' || v_remaining || ' attempt(s) remaining.'
                          ELSE 'Maximum OTP verification attempts exceeded. Order is locked.' END);
    END IF;

    PERFORM set_config('qb.status_note', 'OTP verified at the customer''s doorstep', true);
    UPDATE public.orders SET order_status = 'delivered', delivery_stage = 'delivered',
           picked_up_at = COALESCE(picked_up_at, NOW()), delivered_at = NOW(), updated_at = NOW()
     WHERE id = p_order_id;
    UPDATE public.delivery_partners SET total_deliveries = total_deliveries + 1, active_order_id = NULL,
           status = 'online', updated_at = NOW()
     WHERE id = v_rider;
    RETURN jsonb_build_object('success', true, 'message', 'Delivery verified and completed successfully.');
END;
$$;
REVOKE ALL ON FUNCTION public.verify_doorstep_otp(UUID, TEXT, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.verify_doorstep_otp(UUID, TEXT, UUID) TO authenticated;
