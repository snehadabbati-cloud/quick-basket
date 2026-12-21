-- ============================================================================
-- QUICK BASKET: Phase 4 - Rider <-> customer chat during a delivery
--
--   * The customer and the delivery partner assigned to an order can message
--     each other while the delivery is active (a rider is assigned and the
--     order is not yet delivered or cancelled). Afterwards the chat is
--     read-only.
--   * If the order is reassigned, the previous rider loses access at once.
--   * Phone numbers and e-mail addresses typed into a message are hidden, so
--     neither side learns the other's contact details (Phase 5 adds masked
--     calls). The customer's delivery OTP is hidden too: it must only be
--     shared at the door, never in chat.
--   * Each side sees only the other's first name. Staff can read every chat
--     (for disputes) but do not write in it.
--   * Every write goes through send_order_chat(); nobody inserts directly.
-- Safe to run more than once.
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.order_chat_messages (
    id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    order_id UUID NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
    sender_role TEXT NOT NULL CHECK (sender_role IN ('customer', 'rider', 'system')),
    sender_id UUID,
    rider_id UUID REFERENCES public.delivery_partners(id) ON DELETE SET NULL,  -- rider on the order when sent
    body TEXT NOT NULL CHECK (char_length(body) BETWEEN 1 AND 500),
    redacted BOOLEAN NOT NULL DEFAULT false,  -- contact details or the OTP were hidden
    created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX IF NOT EXISTS idx_order_chat_order ON public.order_chat_messages (order_id, created_at);

CREATE TABLE IF NOT EXISTS public.order_chat_reads (
    order_id UUID NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
    user_id UUID NOT NULL,
    last_read_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (order_id, user_id)
);

-- ---------------------------------------------------------------------------
-- Who is the signed-in user on this order's chat?
--   'customer' (placed the order), 'rider' (currently assigned), 'staff', NULL
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.qb_order_chat_role(p_order_id UUID)
RETURNS TEXT
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
    SELECT CASE
        WHEN auth.uid() IS NULL THEN NULL
        WHEN o.user_id = auth.uid() THEN 'customer'
        WHEN o.rider_id IS NOT NULL AND o.rider_id = public.current_rider_id() THEN 'rider'
        WHEN public.is_order_staff() THEN 'staff'
    END
    FROM public.orders o WHERE o.id = p_order_id;
$$;
REVOKE ALL ON FUNCTION public.qb_order_chat_role(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.qb_order_chat_role(UUID) TO authenticated;

-- The chat accepts messages only while the delivery is active.
CREATE OR REPLACE FUNCTION public.qb_order_chat_open(o public.orders)
RETURNS BOOLEAN LANGUAGE sql STABLE AS $$
    SELECT o.rider_id IS NOT NULL AND o.order_status::TEXT NOT IN ('delivered', 'cancelled');
$$;

-- ---------------------------------------------------------------------------
-- Row level security: read-only for the people on the order
-- ---------------------------------------------------------------------------
ALTER TABLE public.order_chat_messages ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Order chat participants read" ON public.order_chat_messages;
CREATE POLICY "Order chat participants read" ON public.order_chat_messages
    FOR SELECT TO authenticated USING (public.qb_order_chat_role(order_id) IS NOT NULL);
REVOKE ALL ON public.order_chat_messages FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.order_chat_messages TO authenticated;

ALTER TABLE public.order_chat_reads ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Users read own chat read markers" ON public.order_chat_reads;
CREATE POLICY "Users read own chat read markers" ON public.order_chat_reads
    FOR SELECT TO authenticated USING (user_id = auth.uid());
REVOKE ALL ON public.order_chat_reads FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.order_chat_reads TO authenticated;

-- ---------------------------------------------------------------------------
-- Hiding contact details and the OTP
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.qb_order_chat_clean(p_body TEXT, p_otp TEXT)
RETURNS TABLE (body TEXT, redacted BOOLEAN)
LANGUAGE plpgsql IMMUTABLE SET search_path = public
AS $$
DECLARE
    v TEXT := btrim(regexp_replace(COALESCE(p_body, ''), '\s+', ' ', 'g'));
    v_before TEXT;
BEGIN
    v_before := v;
    -- e-mail addresses
    v := regexp_replace(v, '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}', '[contact hidden]', 'g');
    -- phone numbers: 7+ digits, optionally with +, spaces, dots, dashes or brackets between them
    v := regexp_replace(v, '\+?\d[\d\s().-]{5,}\d', '[contact hidden]', 'g');
    -- the delivery OTP (4-6 digits), as a separate number
    IF p_otp IS NOT NULL AND btrim(p_otp) <> '' THEN
        v := regexp_replace(v, '(^|\D)' || btrim(p_otp) || '(\D|$)', '\1[OTP hidden - share it only at your door]\2', 'g');
    END IF;
    body := v;
    redacted := v IS DISTINCT FROM v_before;
    RETURN NEXT;
END $$;

-- ---------------------------------------------------------------------------
-- Functions for the apps
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.send_order_chat(p_order_id UUID, p_body TEXT)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    o public.orders%ROWTYPE;
    v_role TEXT;
    c RECORD;
    m public.order_chat_messages%ROWTYPE;
BEGIN
    IF auth.uid() IS NULL THEN RAISE EXCEPTION 'NOT_SIGNED_IN'; END IF;
    SELECT * INTO o FROM public.orders WHERE id = p_order_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'ORDER_NOT_FOUND'; END IF;
    v_role := public.qb_order_chat_role(p_order_id);
    IF v_role IS NULL THEN RAISE EXCEPTION 'NOT_YOUR_ORDER'; END IF;
    IF v_role = 'staff' THEN
        RAISE EXCEPTION 'NOT_ALLOWED' USING DETAIL = 'Staff can read delivery chats but not write in them.';
    END IF;
    IF NOT public.qb_order_chat_open(o) THEN
        RAISE EXCEPTION 'CHAT_CLOSED' USING DETAIL = CASE
            WHEN o.order_status::TEXT = 'delivered' THEN 'This order was delivered. The chat is now closed.'
            WHEN o.order_status::TEXT = 'cancelled' THEN 'This order was cancelled. The chat is now closed.'
            ELSE 'Chat opens when a delivery partner is assigned.' END;
    END IF;
    SELECT * INTO c FROM public.qb_order_chat_clean(p_body, o.delivery_otp);
    IF c.body = '' THEN RAISE EXCEPTION 'MESSAGE_REQUIRED'; END IF;
    IF char_length(c.body) > 500 THEN
        RAISE EXCEPTION 'MESSAGE_TOO_LONG' USING DETAIL = 'Keep chat messages under 500 characters.';
    END IF;
    IF (SELECT count(*) FROM public.order_chat_messages
        WHERE order_id = p_order_id AND sender_id = auth.uid()
          AND created_at > clock_timestamp() - INTERVAL '2 minutes') >= 20 THEN
        RAISE EXCEPTION 'SLOW_DOWN' USING DETAIL = 'Too many messages. Wait a moment.';
    END IF;

    INSERT INTO public.order_chat_messages (order_id, sender_role, sender_id, rider_id, body, redacted)
    VALUES (o.id, v_role, auth.uid(), o.rider_id, c.body, c.redacted)
    RETURNING * INTO m;
    INSERT INTO public.order_chat_reads (order_id, user_id, last_read_at)
    VALUES (o.id, auth.uid(), clock_timestamp())
    ON CONFLICT (order_id, user_id) DO UPDATE SET last_read_at = EXCLUDED.last_read_at;

    RETURN (to_jsonb(m) - 'sender_id' - 'rider_id') || jsonb_build_object('mine', true);
END $$;

-- The chat for one order, as the signed-in user may see it.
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
        'order_number', o.order_number,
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

CREATE OR REPLACE FUNCTION public.mark_order_chat_read(p_order_id UUID)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    IF public.qb_order_chat_role(p_order_id) IS NULL THEN RAISE EXCEPTION 'NOT_YOUR_ORDER'; END IF;
    INSERT INTO public.order_chat_reads (order_id, user_id, last_read_at)
    VALUES (p_order_id, auth.uid(), clock_timestamp())
    ON CONFLICT (order_id, user_id) DO UPDATE SET last_read_at = EXCLUDED.last_read_at;
END $$;

-- Unread chat messages on the caller's active deliveries (customer: their
-- orders; rider: orders assigned to them). For badges and notifications.
CREATE OR REPLACE FUNCTION public.my_order_chat_unread()
RETURNS JSONB
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
    SELECT COALESCE(jsonb_agg(x ORDER BY x.last_at DESC), '[]'::jsonb) FROM (
        SELECT o.id AS order_id, o.order_number,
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
        GROUP BY o.id, o.order_number
    ) x;
$$;

REVOKE ALL ON FUNCTION public.qb_order_chat_open(public.orders) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.qb_order_chat_clean(TEXT, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.send_order_chat(UUID, TEXT) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.order_chat(UUID) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.mark_order_chat_read(UUID) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.my_order_chat_unread() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.send_order_chat(UUID, TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.order_chat(UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION public.mark_order_chat_read(UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION public.my_order_chat_unread() TO authenticated;

-- Live chat
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime')
       AND NOT EXISTS (SELECT 1 FROM pg_publication_tables WHERE pubname = 'supabase_realtime' AND tablename = 'order_chat_messages') THEN
        ALTER PUBLICATION supabase_realtime ADD TABLE public.order_chat_messages;
    END IF;
END $$;
