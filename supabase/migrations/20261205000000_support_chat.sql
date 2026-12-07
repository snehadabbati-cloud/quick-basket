-- ============================================================================
-- QUICK BASKET: Phase 3 - In-app support tickets with live chat
--
--   * Customers raise tickets about an order (missing / damaged / wrong item,
--     late delivery, payment or refund, rider behaviour, other). A damaged
--     item needs a photo.
--   * Riders raise tickets (customer unreachable, wrong address, vehicle
--     breakdown / accident, app problem, ...). Reporting a delivery issue
--     flags the order AND opens a ticket in one step.
--   * Each ticket has a conversation: participant <-> support staff, live via
--     Realtime. Staff can add internal notes the participant never sees.
--   * Photos go to the private bucket 'support-attachments'. Each user uploads
--     only into their own folder; a file is readable by its uploader, staff,
--     and the people on the ticket it was posted to.
--   * Unread counts per user; staff queue with priority, status, assignment.
--   * Every write goes through the functions below. Nobody inserts or edits
--     messages directly. Phone numbers are never part of a ticket or message.
--
-- Builds on public.support_tickets from 20261202000000_ratings_reviews.sql.
-- Safe to run more than once.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. Ticket columns
-- ---------------------------------------------------------------------------
ALTER TABLE public.support_tickets
    ADD COLUMN IF NOT EXISTS raised_by_rider UUID REFERENCES public.delivery_partners(id) ON DELETE SET NULL,
    ADD COLUMN IF NOT EXISTS last_message_at TIMESTAMPTZ,
    ADD COLUMN IF NOT EXISTS closed_at TIMESTAMPTZ;
UPDATE public.support_tickets SET last_message_at = COALESCE(last_message_at, created_at);
CREATE INDEX IF NOT EXISTS idx_support_tickets_raiser ON public.support_tickets (raised_by, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_support_tickets_rider ON public.support_tickets (raised_by_rider, created_at DESC);

-- ---------------------------------------------------------------------------
-- 2. Messages and read markers
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.support_messages (
    id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    ticket_id UUID NOT NULL REFERENCES public.support_tickets(id) ON DELETE CASCADE,
    sender_id UUID,                       -- auth user; NULL for system messages
    sender_role TEXT NOT NULL CHECK (sender_role IN ('customer', 'rider', 'staff', 'system')),
    sender_name TEXT,                     -- display name shown in the chat
    body TEXT CHECK (body IS NULL OR char_length(body) <= 2000),
    attachment_path TEXT,                 -- object name in the support-attachments bucket
    is_internal_note BOOLEAN NOT NULL DEFAULT false,
    created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    CONSTRAINT support_messages_not_empty CHECK (COALESCE(btrim(body), '') <> '' OR attachment_path IS NOT NULL),
    CONSTRAINT support_messages_notes_are_staff CHECK (NOT is_internal_note OR sender_role IN ('staff', 'system'))
);
CREATE INDEX IF NOT EXISTS idx_support_messages_ticket ON public.support_messages (ticket_id, created_at);
CREATE INDEX IF NOT EXISTS idx_support_messages_attachment ON public.support_messages (attachment_path)
    WHERE attachment_path IS NOT NULL;

CREATE TABLE IF NOT EXISTS public.support_ticket_reads (
    ticket_id UUID NOT NULL REFERENCES public.support_tickets(id) ON DELETE CASCADE,
    user_id UUID NOT NULL,
    last_read_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (ticket_id, user_id)
);

-- ---------------------------------------------------------------------------
-- 3. Who is on a ticket
-- ---------------------------------------------------------------------------
-- The signed-in user raised this (non-internal) ticket, as a customer or as
-- the delivery partner linked to their account.
CREATE OR REPLACE FUNCTION public.qb_owns_ticket(p_ticket_id UUID)
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
    SELECT EXISTS (
        SELECT 1 FROM public.support_tickets t
        WHERE t.id = p_ticket_id
          AND auth.uid() IS NOT NULL
          AND NOT t.is_internal
          AND (t.raised_by = auth.uid()
               OR (t.raised_by_rider IS NOT NULL AND t.raised_by_rider = public.current_rider_id()))
    );
$$;
REVOKE ALL ON FUNCTION public.qb_owns_ticket(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.qb_owns_ticket(UUID) TO authenticated;

-- ---------------------------------------------------------------------------
-- 4. Row level security: read-only to clients; writes only via functions
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS "Raisers read own tickets" ON public.support_tickets;
CREATE POLICY "Raisers read own tickets" ON public.support_tickets
    FOR SELECT TO authenticated USING (public.qb_owns_ticket(id));
-- Staff change tickets through update_support_ticket() only.
DROP POLICY IF EXISTS "Staff update tickets" ON public.support_tickets;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.support_tickets FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.support_tickets TO authenticated;

ALTER TABLE public.support_messages ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Staff read support messages" ON public.support_messages;
CREATE POLICY "Staff read support messages" ON public.support_messages
    FOR SELECT TO authenticated USING (public.is_order_staff());
DROP POLICY IF EXISTS "Participants read their conversation" ON public.support_messages;
CREATE POLICY "Participants read their conversation" ON public.support_messages
    FOR SELECT TO authenticated USING (NOT is_internal_note AND public.qb_owns_ticket(ticket_id));
REVOKE ALL ON public.support_messages FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.support_messages TO authenticated;

ALTER TABLE public.support_ticket_reads ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Users read own read markers" ON public.support_ticket_reads;
CREATE POLICY "Users read own read markers" ON public.support_ticket_reads
    FOR SELECT TO authenticated USING (user_id = auth.uid());
REVOKE ALL ON public.support_ticket_reads FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.support_ticket_reads TO authenticated;

-- ---------------------------------------------------------------------------
-- 5. Private bucket for photos
-- ---------------------------------------------------------------------------
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('support-attachments', 'support-attachments', false, 5242880,
        ARRAY['image/jpeg', 'image/png', 'image/webp', 'image/gif'])
ON CONFLICT (id) DO UPDATE SET public = false, file_size_limit = 5242880,
    allowed_mime_types = ARRAY['image/jpeg', 'image/png', 'image/webp', 'image/gif'];

-- A file can be read by its uploader, by staff, or by anyone who can see a
-- (non-internal) message it was posted in.
CREATE OR REPLACE FUNCTION public.qb_can_read_support_file(p_name TEXT)
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
    SELECT auth.uid() IS NOT NULL AND (
        split_part(p_name, '/', 1) = auth.uid()::text
        OR public.is_order_staff()
        OR EXISTS (SELECT 1 FROM public.support_messages m
                   WHERE m.attachment_path = p_name AND NOT m.is_internal_note
                     AND public.qb_owns_ticket(m.ticket_id))
    );
$$;
REVOKE ALL ON FUNCTION public.qb_can_read_support_file(TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.qb_can_read_support_file(TEXT) TO authenticated;

DROP POLICY IF EXISTS "Users upload own support photos" ON storage.objects;
CREATE POLICY "Users upload own support photos" ON storage.objects
    FOR INSERT TO authenticated
    WITH CHECK (bucket_id = 'support-attachments' AND (storage.foldername(name))[1] = auth.uid()::text);

DROP POLICY IF EXISTS "Ticket participants read support photos" ON storage.objects;
CREATE POLICY "Ticket participants read support photos" ON storage.objects
    FOR SELECT TO authenticated
    USING (bucket_id = 'support-attachments' AND public.qb_can_read_support_file(name));

-- ---------------------------------------------------------------------------
-- 6. Categories
-- ---------------------------------------------------------------------------
-- (code, who, label, needs_order, needs_photo, priority)
CREATE OR REPLACE FUNCTION public.qb_support_category(p_code TEXT)
RETURNS TABLE (code TEXT, raiser TEXT, label TEXT, needs_order BOOLEAN, needs_photo BOOLEAN, priority TEXT)
LANGUAGE sql IMMUTABLE SET search_path = public
AS $$
    SELECT * FROM (VALUES
        ('missing_item',         'customer', 'Missing item',                 true,  false, 'high'),
        ('damaged_item',         'customer', 'Damaged item',                 true,  true,  'high'),
        ('wrong_item',           'customer', 'Wrong item',                   true,  false, 'high'),
        ('late_delivery',        'customer', 'Late delivery',                true,  false, 'normal'),
        ('payment_refund',       'customer', 'Payment or refund',            false, false, 'high'),
        ('rider_behaviour',      'customer', 'Delivery partner behaviour',   true,  false, 'high'),
        ('other',                'customer', 'Something else',               false, false, 'normal'),
        ('customer_unreachable', 'rider',    'Customer not reachable',       true,  false, 'high'),
        ('wrong_address',        'rider',    'Wrong or incomplete address',  true,  false, 'high'),
        ('customer_refused',     'rider',    'Customer refused the order',   true,  false, 'high'),
        ('otp_problem',          'rider',    'Delivery OTP not working',     true,  false, 'high'),
        ('items_problem',        'rider',    'Damaged or missing items',     true,  false, 'high'),
        ('vehicle_breakdown',    'rider',    'Vehicle breakdown or accident', false, false, 'urgent'),
        ('app_problem',          'rider',    'App problem',                  false, false, 'normal'),
        ('rider_other',          'rider',    'Something else',               false, false, 'normal')
    ) AS c(code, raiser, label, needs_order, needs_photo, priority)
    WHERE c.code = p_code;
$$;

-- ---------------------------------------------------------------------------
-- 7. Internal helpers
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.qb_support_clean_body(p_body TEXT)
RETURNS TEXT LANGUAGE sql IMMUTABLE AS $$
    SELECT NULLIF(btrim(p_body), '');
$$;

-- Attachments must be the caller's own upload in the support bucket.
CREATE OR REPLACE FUNCTION public.qb_support_check_attachment(p_path TEXT)
RETURNS TEXT
LANGUAGE plpgsql STABLE SET search_path = public
AS $$
BEGIN
    IF p_path IS NULL OR btrim(p_path) = '' THEN RETURN NULL; END IF;
    IF split_part(p_path, '/', 1) <> auth.uid()::text OR p_path LIKE '%..%' OR char_length(p_path) > 300 THEN
        RAISE EXCEPTION 'INVALID_ATTACHMENT' USING DETAIL = 'Upload the photo again and retry.';
    END IF;
    RETURN p_path;
END $$;

CREATE OR REPLACE FUNCTION public.qb_support_mark_read(p_ticket_id UUID)
RETURNS VOID
LANGUAGE sql SECURITY DEFINER SET search_path = public
AS $$
    INSERT INTO public.support_ticket_reads (ticket_id, user_id, last_read_at)
    VALUES (p_ticket_id, auth.uid(), clock_timestamp())
    ON CONFLICT (ticket_id, user_id) DO UPDATE SET last_read_at = EXCLUDED.last_read_at;
$$;

-- Creates the ticket and its first message. Called by create_support_ticket()
-- and report_delivery_issue() after their own checks.
CREATE OR REPLACE FUNCTION public.qb_support_open_ticket(p_category TEXT, p_message TEXT, p_order_id UUID,
                                                         p_attachment_path TEXT)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    cat RECORD;
    o public.orders%ROWTYPE;
    v_rider UUID := public.current_rider_id();
    v_body TEXT := public.qb_support_clean_body(p_message);
    v_file TEXT := public.qb_support_check_attachment(p_attachment_path);
    v_name TEXT;
    t public.support_tickets%ROWTYPE;
    v_reused BOOLEAN := false;
BEGIN
    IF auth.uid() IS NULL THEN RAISE EXCEPTION 'NOT_SIGNED_IN'; END IF;
    SELECT * INTO cat FROM public.qb_support_category(p_category);
    IF NOT FOUND THEN RAISE EXCEPTION 'INVALID_CATEGORY' USING DETAIL = COALESCE(p_category, ''); END IF;
    IF cat.raiser = 'rider' AND v_rider IS NULL THEN
        RAISE EXCEPTION 'NOT_A_RIDER' USING DETAIL = 'Only delivery partners can raise this kind of issue.';
    END IF;
    IF v_body IS NULL AND v_file IS NULL THEN
        RAISE EXCEPTION 'MESSAGE_REQUIRED' USING DETAIL = 'Tell us what happened.';
    END IF;
    IF char_length(COALESCE(v_body, '')) > 2000 THEN
        RAISE EXCEPTION 'MESSAGE_TOO_LONG' USING DETAIL = 'Keep the message under 2000 characters.';
    END IF;
    IF cat.needs_photo AND v_file IS NULL THEN
        RAISE EXCEPTION 'PHOTO_REQUIRED' USING DETAIL = 'Add a photo of the damaged item.';
    END IF;
    IF cat.needs_order AND p_order_id IS NULL THEN
        RAISE EXCEPTION 'ORDER_REQUIRED' USING DETAIL = 'Choose the order this is about.';
    END IF;

    IF p_order_id IS NOT NULL THEN
        SELECT * INTO o FROM public.orders WHERE id = p_order_id;
        IF NOT FOUND THEN RAISE EXCEPTION 'ORDER_NOT_FOUND'; END IF;
        IF cat.raiser = 'customer' AND o.user_id IS DISTINCT FROM auth.uid() THEN
            RAISE EXCEPTION 'NOT_YOUR_ORDER';
        END IF;
        IF cat.raiser = 'rider' AND o.rider_id IS DISTINCT FROM v_rider THEN
            RAISE EXCEPTION 'NOT_YOUR_ORDER' USING DETAIL = 'You are not assigned to this delivery.';
        END IF;
    END IF;

    -- Same problem raised again on the same order: add to the open ticket.
    SELECT * INTO t FROM public.support_tickets
    WHERE raised_by = auth.uid() AND category = p_category AND NOT is_internal
      AND order_id IS NOT DISTINCT FROM p_order_id AND status IN ('open', 'in_progress')
    ORDER BY created_at DESC LIMIT 1;
    IF FOUND THEN
        v_reused := true;
    ELSE
        IF (SELECT count(*) FROM public.support_tickets
            WHERE raised_by = auth.uid() AND created_at > NOW() - INTERVAL '1 day') >= 15 THEN
            RAISE EXCEPTION 'TOO_MANY_TICKETS' USING DETAIL = 'You have raised many tickets today. Reply on an open one instead.';
        END IF;
        INSERT INTO public.support_tickets (order_id, raised_by, raised_by_role, raised_by_rider, category, subject,
                                            description, priority, last_message_at)
        VALUES (p_order_id, (SELECT id FROM public.profiles WHERE id = auth.uid()), cat.raiser,
                CASE WHEN cat.raiser = 'rider' THEN v_rider END, p_category,
                cat.label || CASE WHEN o.id IS NOT NULL THEN ' · ' || o.order_number ELSE '' END,
                left(COALESCE(v_body, 'Photo attached'), 2000), cat.priority, clock_timestamp())
        RETURNING * INTO t;
    END IF;

    v_name := CASE WHEN cat.raiser = 'rider'
                   THEN (SELECT name FROM public.delivery_partners WHERE id = v_rider)
                   ELSE (SELECT full_name FROM public.profiles WHERE id = auth.uid()) END;
    INSERT INTO public.support_messages (ticket_id, sender_id, sender_role, sender_name, body, attachment_path)
    VALUES (t.id, auth.uid(), cat.raiser, v_name, v_body, v_file);
    UPDATE public.support_tickets SET last_message_at = clock_timestamp(), updated_at = NOW() WHERE id = t.id;
    PERFORM public.qb_support_mark_read(t.id);

    RETURN jsonb_build_object('ticket_id', t.id, 'ticket_number', t.ticket_number, 'reused', v_reused,
                              'status', t.status, 'priority', t.priority);
END $$;

-- ---------------------------------------------------------------------------
-- 8. Functions for the apps
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.create_support_ticket(p_category TEXT, p_message TEXT,
                                                        p_order_id UUID DEFAULT NULL,
                                                        p_attachment_path TEXT DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    RETURN public.qb_support_open_ticket(p_category, p_message, p_order_id, p_attachment_path);
END $$;

-- The rider reports a delivery problem: the order is flagged for the store
-- team (as before) and a ticket opens, in one transaction.
CREATE OR REPLACE FUNCTION public.report_delivery_issue(p_order_id UUID, p_category TEXT, p_note TEXT DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    cat RECORD;
    v_note TEXT := public.qb_support_clean_body(p_note);
    v_text TEXT;
BEGIN
    SELECT * INTO cat FROM public.qb_support_category(p_category);
    IF NOT FOUND OR cat.raiser <> 'rider' THEN
        RAISE EXCEPTION 'INVALID_CATEGORY' USING DETAIL = COALESCE(p_category, '');
    END IF;
    v_text := 'Rider reported issue: ' || cat.label || COALESCE(' — ' || v_note, '');
    PERFORM public.set_delivery_stage(p_order_id, 'issue_reported', v_text);
    RETURN public.qb_support_open_ticket(p_category, COALESCE(v_note, cat.label), p_order_id, NULL);
END $$;

CREATE OR REPLACE FUNCTION public.send_support_message(p_ticket_id UUID, p_body TEXT,
                                                       p_attachment_path TEXT DEFAULT NULL,
                                                       p_internal BOOLEAN DEFAULT false)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    t public.support_tickets%ROWTYPE;
    v_staff BOOLEAN := public.is_order_staff();
    v_owner BOOLEAN;
    v_body TEXT := public.qb_support_clean_body(p_body);
    v_file TEXT := public.qb_support_check_attachment(p_attachment_path);
    v_internal BOOLEAN := COALESCE(p_internal, false);
    v_role TEXT;
    v_name TEXT;
    m public.support_messages%ROWTYPE;
BEGIN
    IF auth.uid() IS NULL THEN RAISE EXCEPTION 'NOT_SIGNED_IN'; END IF;
    SELECT * INTO t FROM public.support_tickets WHERE id = p_ticket_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'TICKET_NOT_FOUND'; END IF;
    v_owner := public.qb_owns_ticket(t.id);
    IF NOT v_staff AND NOT v_owner THEN RAISE EXCEPTION 'TICKET_NOT_FOUND'; END IF;
    IF v_body IS NULL AND v_file IS NULL THEN RAISE EXCEPTION 'MESSAGE_REQUIRED'; END IF;
    IF char_length(COALESCE(v_body, '')) > 2000 THEN RAISE EXCEPTION 'MESSAGE_TOO_LONG'; END IF;

    IF v_staff AND NOT v_owner THEN
        v_role := 'staff';
        v_name := 'QuickBasket Support';
        -- Internal tickets (e.g. low ratings) have nobody to talk to: notes only.
        IF t.is_internal THEN v_internal := true; END IF;
    ELSE
        IF v_internal THEN RAISE EXCEPTION 'NOT_ALLOWED' USING DETAIL = 'Only support staff add internal notes.'; END IF;
        v_role := CASE WHEN t.raised_by_role = 'rider' THEN 'rider' ELSE 'customer' END;
        v_name := CASE WHEN v_role = 'rider'
                       THEN (SELECT name FROM public.delivery_partners WHERE id = t.raised_by_rider)
                       ELSE (SELECT full_name FROM public.profiles WHERE id = auth.uid()) END;
        IF (SELECT count(*) FROM public.support_messages
            WHERE sender_id = auth.uid() AND created_at > clock_timestamp() - INTERVAL '10 minutes') >= 30 THEN
            RAISE EXCEPTION 'SLOW_DOWN' USING DETAIL = 'Too many messages. Wait a few minutes.';
        END IF;
    END IF;

    IF t.status = 'closed' AND NOT (v_role = 'staff' AND v_internal) THEN
        RAISE EXCEPTION 'TICKET_CLOSED' USING DETAIL = 'This ticket is closed. Raise a new one if you still need help.';
    END IF;

    INSERT INTO public.support_messages (ticket_id, sender_id, sender_role, sender_name, body, attachment_path, is_internal_note)
    VALUES (t.id, auth.uid(), v_role, v_name, v_body, v_file, v_internal)
    RETURNING * INTO m;

    UPDATE public.support_tickets SET
        last_message_at = CASE WHEN v_internal THEN last_message_at ELSE m.created_at END,
        updated_at = NOW(),
        -- A reply from the customer / rider reopens a resolved ticket; a staff
        -- reply picks up an open one.
        status = CASE
                     WHEN v_role <> 'staff' AND status = 'resolved' THEN 'open'
                     WHEN v_role = 'staff' AND NOT v_internal AND status = 'open' THEN 'in_progress'
                     ELSE status END,
        resolved_at = CASE WHEN v_role <> 'staff' AND status = 'resolved' THEN NULL ELSE resolved_at END,
        assigned_to = CASE WHEN v_role = 'staff' AND assigned_to IS NULL
                           THEN (SELECT id FROM public.profiles WHERE id = auth.uid()) ELSE assigned_to END
    WHERE id = t.id;
    PERFORM public.qb_support_mark_read(t.id);

    RETURN to_jsonb(m) - 'sender_id';
END $$;

CREATE OR REPLACE FUNCTION public.mark_support_ticket_read(p_ticket_id UUID)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    IF auth.uid() IS NULL OR NOT (public.is_order_staff() OR public.qb_owns_ticket(p_ticket_id)) THEN
        RAISE EXCEPTION 'TICKET_NOT_FOUND';
    END IF;
    PERFORM public.qb_support_mark_read(p_ticket_id);
END $$;

-- Staff: change status / priority, take or release the ticket.
CREATE OR REPLACE FUNCTION public.update_support_ticket(p_ticket_id UUID, p_status TEXT DEFAULT NULL,
                                                        p_priority TEXT DEFAULT NULL,
                                                        p_assign_to_me BOOLEAN DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    t public.support_tickets%ROWTYPE;
    v_note TEXT;
BEGIN
    IF NOT public.is_order_staff() THEN RAISE EXCEPTION 'NOT_ALLOWED' USING DETAIL = 'Support staff only.'; END IF;
    SELECT * INTO t FROM public.support_tickets WHERE id = p_ticket_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'TICKET_NOT_FOUND'; END IF;
    IF p_status IS NOT NULL AND p_status NOT IN ('open', 'in_progress', 'resolved', 'closed') THEN
        RAISE EXCEPTION 'INVALID_STATUS' USING DETAIL = p_status;
    END IF;
    IF p_priority IS NOT NULL AND p_priority NOT IN ('low', 'normal', 'high', 'urgent') THEN
        RAISE EXCEPTION 'INVALID_PRIORITY' USING DETAIL = p_priority;
    END IF;

    UPDATE public.support_tickets SET
        status = COALESCE(p_status, status),
        priority = COALESCE(p_priority, priority),
        resolved_at = CASE WHEN p_status = 'resolved' THEN NOW()
                           WHEN p_status IN ('open', 'in_progress') THEN NULL ELSE resolved_at END,
        closed_at = CASE WHEN p_status = 'closed' THEN NOW()
                         WHEN p_status IS NOT NULL THEN NULL ELSE closed_at END,
        assigned_to = CASE WHEN p_assign_to_me IS TRUE THEN (SELECT id FROM public.profiles WHERE id = auth.uid())
                           WHEN p_assign_to_me IS FALSE THEN NULL ELSE assigned_to END,
        updated_at = NOW()
    WHERE id = t.id
    RETURNING * INTO t;

    -- Tell the participant when the outcome changes.
    IF p_status IS NOT NULL AND NOT t.is_internal THEN
        v_note := CASE p_status
            WHEN 'resolved' THEN 'Support marked this ticket as resolved. Reply here if you still need help.'
            WHEN 'closed' THEN 'This ticket is closed.'
            WHEN 'in_progress' THEN 'Support is looking into this.'
            ELSE 'This ticket was reopened.' END;
        INSERT INTO public.support_messages (ticket_id, sender_role, sender_name, body)
        VALUES (t.id, 'system', 'QuickBasket', v_note);
        UPDATE public.support_tickets SET last_message_at = clock_timestamp() WHERE id = t.id;
    END IF;
    RETURN to_jsonb(t);
END $$;

-- Tickets the signed-in customer / rider raised, newest activity first.
CREATE OR REPLACE FUNCTION public.my_support_tickets()
RETURNS JSONB
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
    SELECT COALESCE(jsonb_agg(x ORDER BY x.last_at DESC), '[]'::jsonb) FROM (
        SELECT t.id, t.ticket_number, t.category, t.subject, t.status, t.priority, t.order_id,
               o.order_number, t.created_at, t.resolved_at,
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

-- One ticket with its conversation (internal notes for staff only).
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
            'order_number', o.order_number,
            'raiser_name', CASE WHEN v_staff THEN COALESCE(dp.name, p.full_name) END,
            'assigned_name', CASE WHEN v_staff THEN a.full_name END),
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

-- Staff queue: every ticket with who raised it and unread counts.
CREATE OR REPLACE FUNCTION public.admin_support_queue()
RETURNS JSONB
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    IF NOT public.is_order_staff() THEN RAISE EXCEPTION 'NOT_ALLOWED' USING DETAIL = 'Support staff only.'; END IF;
    RETURN (
        SELECT COALESCE(jsonb_agg(x ORDER BY x.last_at DESC), '[]'::jsonb) FROM (
            SELECT t.id, t.ticket_number, t.category, t.subject, t.description, t.status, t.priority,
                   t.raised_by_role, t.is_internal, t.source_kind, t.order_id, o.order_number,
                   COALESCE(dp.name, p.full_name) AS raiser_name, a.full_name AS assigned_name,
                   (t.assigned_to = auth.uid()) AS assigned_to_me,
                   t.created_at, t.resolved_at, COALESCE(t.last_message_at, t.created_at) AS last_at,
                   (SELECT left(COALESCE(m.body, 'Photo'), 120) FROM public.support_messages m
                     WHERE m.ticket_id = t.id ORDER BY m.created_at DESC LIMIT 1) AS last_message,
                   (SELECT count(*) FROM public.support_messages m
                     WHERE m.ticket_id = t.id AND m.sender_role IN ('customer', 'rider')
                       AND m.created_at > COALESCE((SELECT r.last_read_at FROM public.support_ticket_reads r
                                                    WHERE r.ticket_id = t.id AND r.user_id = auth.uid()), '-infinity'))::int AS unread
            FROM public.support_tickets t
            LEFT JOIN public.orders o ON o.id = t.order_id
            LEFT JOIN public.profiles p ON p.id = t.raised_by
            LEFT JOIN public.delivery_partners dp ON dp.id = t.raised_by_rider
            LEFT JOIN public.profiles a ON a.id = t.assigned_to
        ) x);
END $$;

-- ---------------------------------------------------------------------------
-- 9. Grants
-- ---------------------------------------------------------------------------
REVOKE ALL ON FUNCTION public.qb_support_category(TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.qb_support_clean_body(TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.qb_support_check_attachment(TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.qb_support_mark_read(UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.qb_support_open_ticket(TEXT, TEXT, UUID, TEXT) FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.create_support_ticket(TEXT, TEXT, UUID, TEXT) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.report_delivery_issue(UUID, TEXT, TEXT) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.send_support_message(UUID, TEXT, TEXT, BOOLEAN) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.mark_support_ticket_read(UUID) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.update_support_ticket(UUID, TEXT, TEXT, BOOLEAN) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.my_support_tickets() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.support_ticket_thread(UUID) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_support_queue() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_support_ticket(TEXT, TEXT, UUID, TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.report_delivery_issue(UUID, TEXT, TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.send_support_message(UUID, TEXT, TEXT, BOOLEAN) TO authenticated;
GRANT EXECUTE ON FUNCTION public.mark_support_ticket_read(UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION public.update_support_ticket(UUID, TEXT, TEXT, BOOLEAN) TO authenticated;
GRANT EXECUTE ON FUNCTION public.my_support_tickets() TO authenticated;
GRANT EXECUTE ON FUNCTION public.support_ticket_thread(UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_support_queue() TO authenticated;

-- ---------------------------------------------------------------------------
-- 10. Realtime (live chat). Realtime applies the RLS above to each listener.
-- ---------------------------------------------------------------------------
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime') THEN
        IF NOT EXISTS (SELECT 1 FROM pg_publication_tables WHERE pubname = 'supabase_realtime' AND tablename = 'support_messages') THEN
            ALTER PUBLICATION supabase_realtime ADD TABLE public.support_messages;
        END IF;
        IF NOT EXISTS (SELECT 1 FROM pg_publication_tables WHERE pubname = 'supabase_realtime' AND tablename = 'support_tickets') THEN
            ALTER PUBLICATION supabase_realtime ADD TABLE public.support_tickets;
        END IF;
    END IF;
END $$;
