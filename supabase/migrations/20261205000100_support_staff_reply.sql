-- ============================================================================
-- QUICK BASKET: Phase 3 fix - replies from the Admin panel always count as
-- Support, even when the staff member also raised the ticket (for example
-- when testing with one account as both customer and admin).
--
-- Adds p_as_staff to send_support_message(). The Admin Support page sends
-- p_as_staff = true; the customer and rider apps never do. Only staff can use
-- it (is_order_staff() is checked in the database).
-- Safe to run more than once.
-- ============================================================================

DROP FUNCTION IF EXISTS public.send_support_message(UUID, TEXT, TEXT, BOOLEAN);

CREATE OR REPLACE FUNCTION public.send_support_message(p_ticket_id UUID, p_body TEXT,
                                                       p_attachment_path TEXT DEFAULT NULL,
                                                       p_internal BOOLEAN DEFAULT false,
                                                       p_as_staff BOOLEAN DEFAULT false)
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
    IF COALESCE(p_as_staff, false) AND NOT v_staff THEN
        RAISE EXCEPTION 'NOT_ALLOWED' USING DETAIL = 'Support staff only.';
    END IF;
    IF v_body IS NULL AND v_file IS NULL THEN RAISE EXCEPTION 'MESSAGE_REQUIRED'; END IF;
    IF char_length(COALESCE(v_body, '')) > 2000 THEN RAISE EXCEPTION 'MESSAGE_TOO_LONG'; END IF;

    IF v_staff AND (NOT v_owner OR COALESCE(p_as_staff, false)) THEN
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

REVOKE ALL ON FUNCTION public.send_support_message(UUID, TEXT, TEXT, BOOLEAN, BOOLEAN) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.send_support_message(UUID, TEXT, TEXT, BOOLEAN, BOOLEAN) TO authenticated;
