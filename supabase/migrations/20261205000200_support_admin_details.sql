-- ============================================================================
-- QUICK BASKET: Phase 3 - details for the redesigned Admin Support page
--
--   * support_ticket_thread(): for STAFF only, adds the raiser's phone number
--     and when the order was placed. Customers and riders never receive a
--     phone number (theirs or anyone else's) from this function.
--   * update_support_ticket(): assigning / releasing a ticket adds a line to
--     the conversation ("Ticket assigned to Store Manager"). It is an internal
--     line: only staff see it, so customers never see staff names.
-- Safe to run more than once.
-- ============================================================================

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

CREATE OR REPLACE FUNCTION public.update_support_ticket(p_ticket_id UUID, p_status TEXT DEFAULT NULL,
                                                        p_priority TEXT DEFAULT NULL,
                                                        p_assign_to_me BOOLEAN DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    t public.support_tickets%ROWTYPE;
    v_before public.support_tickets%ROWTYPE;
    v_note TEXT;
    v_me TEXT := (SELECT full_name FROM public.profiles WHERE id = auth.uid());
BEGIN
    IF NOT public.is_order_staff() THEN RAISE EXCEPTION 'NOT_ALLOWED' USING DETAIL = 'Support staff only.'; END IF;
    SELECT * INTO v_before FROM public.support_tickets WHERE id = p_ticket_id FOR UPDATE;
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
    WHERE id = v_before.id
    RETURNING * INTO t;

    -- Tell the participant when the outcome changes.
    IF p_status IS NOT NULL AND p_status IS DISTINCT FROM v_before.status AND NOT t.is_internal THEN
        v_note := CASE p_status
            WHEN 'resolved' THEN 'Support marked this ticket as resolved. Reply here if you still need help.'
            WHEN 'closed' THEN 'This ticket is closed.'
            WHEN 'in_progress' THEN 'Support is looking into this.'
            ELSE 'This ticket was reopened.' END;
        INSERT INTO public.support_messages (ticket_id, sender_role, sender_name, body)
        VALUES (t.id, 'system', 'QuickBasket', v_note);
        UPDATE public.support_tickets SET last_message_at = clock_timestamp() WHERE id = t.id;
    END IF;

    -- Assignment changes: a line for the team only.
    IF p_assign_to_me IS NOT NULL AND t.assigned_to IS DISTINCT FROM v_before.assigned_to THEN
        INSERT INTO public.support_messages (ticket_id, sender_role, sender_name, body, is_internal_note)
        VALUES (t.id, 'system', 'QuickBasket',
                CASE WHEN p_assign_to_me THEN 'Ticket assigned to ' || COALESCE(v_me, 'a team member')
                     ELSE COALESCE(v_me, 'A team member') || ' released this ticket' END,
                true);
    END IF;
    RETURN to_jsonb(t);
END $$;

REVOKE ALL ON FUNCTION public.support_ticket_thread(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.support_ticket_thread(UUID) TO authenticated;
REVOKE ALL ON FUNCTION public.update_support_ticket(UUID, TEXT, TEXT, BOOLEAN) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_support_ticket(UUID, TEXT, TEXT, BOOLEAN) TO authenticated;
