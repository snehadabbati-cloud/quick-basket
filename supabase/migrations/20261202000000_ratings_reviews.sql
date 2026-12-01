-- ============================================================================
-- QUICK BASKET: Phase 1 - Ratings and reviews after delivery
--
--   * The customer who placed an order rates the delivery partner (1-5 stars,
--     quick tags, optional comment) and each product (1-5 stars, optional
--     review) - only after delivery, within 7 days of delivery.
--   * A review can be edited for 24 hours after it was first submitted; then
--     it is final.
--   * Product and rider ratings are recalculated by the database from visible
--     reviews. Demo ratings copied from the old app catalog are replaced by
--     real ones (no reviews yet = no rating).
--   * Staff can hide abusive reviews (hidden reviews do not count).
--   * A rating of 2 stars or fewer opens an internal support ticket.
--   * Riders see their average, counts and feedback tags - never customer
--     names or written comments.
--
-- support_tickets is created here with its full shape; Phase 3 adds the
-- conversation, customer/rider tickets and the Admin Support section.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 0. Support tickets (shape shared with Phase 3)
-- ---------------------------------------------------------------------------
CREATE SEQUENCE IF NOT EXISTS public.support_ticket_seq START 1001;

CREATE TABLE IF NOT EXISTS public.support_tickets (
    id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    ticket_number TEXT UNIQUE NOT NULL DEFAULT ('T-' || nextval('public.support_ticket_seq')),
    order_id UUID REFERENCES public.orders(id) ON DELETE SET NULL,
    raised_by UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
    raised_by_role TEXT NOT NULL CHECK (raised_by_role IN ('customer', 'rider', 'system')),
    category TEXT NOT NULL,
    subject TEXT NOT NULL,
    description TEXT,
    status TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'in_progress', 'resolved', 'closed')),
    priority TEXT NOT NULL DEFAULT 'normal' CHECK (priority IN ('low', 'normal', 'high', 'urgent')),
    -- Internal tickets (e.g. raised automatically from a low rating) are only
    -- visible to staff.
    is_internal BOOLEAN NOT NULL DEFAULT false,
    source_kind TEXT,          -- 'rider_review' | 'product_review' for automatic tickets
    source_id UUID,
    assigned_to UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    resolved_at TIMESTAMPTZ
);
CREATE INDEX IF NOT EXISTS idx_support_tickets_status ON public.support_tickets (status, priority, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_support_tickets_order ON public.support_tickets (order_id);
CREATE UNIQUE INDEX IF NOT EXISTS uq_support_tickets_source ON public.support_tickets (source_kind, source_id)
    WHERE source_id IS NOT NULL;

ALTER TABLE public.support_tickets ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Staff read tickets" ON public.support_tickets;
CREATE POLICY "Staff read tickets" ON public.support_tickets
    FOR SELECT TO authenticated USING (public.is_order_staff());
DROP POLICY IF EXISTS "Staff update tickets" ON public.support_tickets;
CREATE POLICY "Staff update tickets" ON public.support_tickets
    FOR UPDATE TO authenticated USING (public.is_order_staff()) WITH CHECK (public.is_order_staff());
DROP POLICY IF EXISTS "Raisers read own tickets" ON public.support_tickets;
CREATE POLICY "Raisers read own tickets" ON public.support_tickets
    FOR SELECT TO authenticated USING (NOT is_internal AND raised_by = auth.uid());

-- ---------------------------------------------------------------------------
-- 1. Review tables
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.rider_reviews (
    id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    order_id UUID NOT NULL UNIQUE REFERENCES public.orders(id) ON DELETE CASCADE,
    rider_id UUID NOT NULL REFERENCES public.delivery_partners(id) ON DELETE CASCADE,
    customer_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
    rating SMALLINT NOT NULL CHECK (rating BETWEEN 1 AND 5),
    tags TEXT[] NOT NULL DEFAULT ARRAY[]::TEXT[],
    comment TEXT CHECK (comment IS NULL OR char_length(comment) <= 1000),
    is_hidden BOOLEAN NOT NULL DEFAULT false,
    hidden_reason TEXT,
    hidden_by UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
    hidden_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_rider_reviews_rider ON public.rider_reviews (rider_id, created_at DESC);

CREATE TABLE IF NOT EXISTS public.product_reviews (
    id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    order_item_id UUID NOT NULL UNIQUE REFERENCES public.order_items(id) ON DELETE CASCADE,
    order_id UUID NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
    product_id UUID NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
    variant_id UUID REFERENCES public.product_variants(id) ON DELETE SET NULL,
    customer_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
    rating SMALLINT NOT NULL CHECK (rating BETWEEN 1 AND 5),
    comment TEXT CHECK (comment IS NULL OR char_length(comment) <= 2000),
    is_hidden BOOLEAN NOT NULL DEFAULT false,
    hidden_reason TEXT,
    hidden_by UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
    hidden_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_product_reviews_product ON public.product_reviews (product_id, created_at DESC);

ALTER TABLE public.rider_reviews ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.product_reviews ENABLE ROW LEVEL SECURITY;

-- Customers read their own reviews; staff read all. Nobody writes directly:
-- submit_order_review() and set_review_hidden() do. Riders never read these
-- tables (they get my_rider_feedback()); the public reads product reviews
-- through public_product_reviews (no customer identity).
DROP POLICY IF EXISTS "Customers read own rider reviews" ON public.rider_reviews;
CREATE POLICY "Customers read own rider reviews" ON public.rider_reviews
    FOR SELECT TO authenticated USING (customer_id = auth.uid());
DROP POLICY IF EXISTS "Staff read rider reviews" ON public.rider_reviews;
CREATE POLICY "Staff read rider reviews" ON public.rider_reviews
    FOR SELECT TO authenticated USING (public.is_order_staff());
DROP POLICY IF EXISTS "Customers read own product reviews" ON public.product_reviews;
CREATE POLICY "Customers read own product reviews" ON public.product_reviews
    FOR SELECT TO authenticated USING (customer_id = auth.uid());
DROP POLICY IF EXISTS "Staff read product reviews" ON public.product_reviews;
CREATE POLICY "Staff read product reviews" ON public.product_reviews
    FOR SELECT TO authenticated USING (public.is_order_staff());

-- Public product reviews: visible ones only, no customer identity.
CREATE OR REPLACE VIEW public.public_product_reviews WITH (security_barrier = true) AS
SELECT pr.id, pr.product_id, pr.variant_id, pv.unit AS variant_unit, pr.rating, pr.comment,
       pr.created_at, (pr.updated_at > pr.created_at + INTERVAL '1 second') AS edited,
       true AS verified_purchase
FROM public.product_reviews pr
LEFT JOIN public.product_variants pv ON pv.id = pr.variant_id
WHERE NOT pr.is_hidden;
GRANT SELECT ON public.public_product_reviews TO anon, authenticated;

-- ---------------------------------------------------------------------------
-- 2. Aggregates: real ratings only
-- ---------------------------------------------------------------------------
ALTER TABLE public.delivery_partners ADD COLUMN IF NOT EXISTS rating_count INT NOT NULL DEFAULT 0;
ALTER TABLE public.delivery_partners ALTER COLUMN rating DROP DEFAULT;

CREATE OR REPLACE FUNCTION public.qb_recalc_product_rating(p_product_id UUID)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
    UPDATE public.products p SET
        rating = (SELECT ROUND(AVG(r.rating)::NUMERIC, 1) FROM public.product_reviews r
                   WHERE r.product_id = p.id AND NOT r.is_hidden),
        review_count = (SELECT COUNT(*) FROM public.product_reviews r
                         WHERE r.product_id = p.id AND NOT r.is_hidden)
    WHERE p.id = p_product_id;
END $$;

CREATE OR REPLACE FUNCTION public.qb_recalc_rider_rating(p_rider_id UUID)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
    PERFORM set_config('qb.order_write', 'on', true);
    UPDATE public.delivery_partners d SET
        rating = (SELECT ROUND(AVG(r.rating)::NUMERIC, 1) FROM public.rider_reviews r
                   WHERE r.rider_id = d.id AND NOT r.is_hidden),
        rating_count = (SELECT COUNT(*) FROM public.rider_reviews r
                         WHERE r.rider_id = d.id AND NOT r.is_hidden)
    WHERE d.id = p_rider_id;
END $$;

CREATE OR REPLACE FUNCTION public.qb_after_review_change()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    rec RECORD;
    v_kind TEXT := CASE WHEN TG_TABLE_NAME = 'rider_reviews' THEN 'rider_review' ELSE 'product_review' END;
    v_subject TEXT;
BEGIN
    rec := COALESCE(NEW, OLD);
    IF TG_TABLE_NAME = 'rider_reviews' THEN
        PERFORM public.qb_recalc_rider_rating(rec.rider_id);
        IF TG_OP = 'UPDATE' AND OLD.rider_id IS DISTINCT FROM NEW.rider_id THEN
            PERFORM public.qb_recalc_rider_rating(OLD.rider_id);
        END IF;
    ELSE
        PERFORM public.qb_recalc_product_rating(rec.product_id);
    END IF;

    -- 2 stars or fewer: open (or reopen) an internal follow-up ticket.
    IF TG_OP <> 'DELETE' AND NEW.rating <= 2 AND NOT NEW.is_hidden
       AND (TG_OP = 'INSERT' OR OLD.rating > 2 OR OLD.is_hidden) THEN
        IF TG_TABLE_NAME = 'rider_reviews' THEN
            v_subject := format('%s-star delivery rating', NEW.rating);
        ELSE
            v_subject := format('%s-star review: %s', NEW.rating,
                (SELECT name FROM public.products WHERE id = NEW.product_id));
        END IF;
        INSERT INTO public.support_tickets (order_id, raised_by, raised_by_role, category, subject, description,
                                            priority, is_internal, source_kind, source_id)
        VALUES (NEW.order_id, NEW.customer_id, 'system', 'low_rating', v_subject, NEW.comment,
                CASE WHEN NEW.rating = 1 THEN 'high' ELSE 'normal' END, true, v_kind, NEW.id)
        ON CONFLICT (source_kind, source_id) WHERE source_id IS NOT NULL DO UPDATE
            SET subject = EXCLUDED.subject, description = EXCLUDED.description,
                priority = EXCLUDED.priority,
                status = CASE WHEN public.support_tickets.status IN ('resolved', 'closed') THEN 'open'
                              ELSE public.support_tickets.status END,
                updated_at = NOW();
    END IF;
    RETURN rec;
END $$;

DROP TRIGGER IF EXISTS qb_rider_reviews_changed ON public.rider_reviews;
CREATE TRIGGER qb_rider_reviews_changed AFTER INSERT OR UPDATE OR DELETE ON public.rider_reviews
    FOR EACH ROW EXECUTE FUNCTION public.qb_after_review_change();
DROP TRIGGER IF EXISTS qb_product_reviews_changed ON public.product_reviews;
CREATE TRIGGER qb_product_reviews_changed AFTER INSERT OR UPDATE OR DELETE ON public.product_reviews
    FOR EACH ROW EXECUTE FUNCTION public.qb_after_review_change();

REVOKE ALL ON FUNCTION public.qb_recalc_product_rating(UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.qb_recalc_rider_rating(UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.qb_after_review_change() FROM PUBLIC, anon, authenticated;

-- Replace demo ratings with real ones (none yet for most products / riders).
UPDATE public.products p SET
    rating = (SELECT ROUND(AVG(r.rating)::NUMERIC, 1) FROM public.product_reviews r WHERE r.product_id = p.id AND NOT r.is_hidden),
    review_count = (SELECT COUNT(*) FROM public.product_reviews r WHERE r.product_id = p.id AND NOT r.is_hidden);
UPDATE public.delivery_partners d SET
    rating = (SELECT ROUND(AVG(r.rating)::NUMERIC, 1) FROM public.rider_reviews r WHERE r.rider_id = d.id AND NOT r.is_hidden),
    rating_count = (SELECT COUNT(*) FROM public.rider_reviews r WHERE r.rider_id = d.id AND NOT r.is_hidden);
ALTER TABLE public.products ALTER COLUMN rating DROP DEFAULT;

-- ---------------------------------------------------------------------------
-- 3. Submitting / editing a review (customer)
--
--    p_rider:    { rating, tags[], comment }           (optional)
--    p_products: [ { variant_id, rating, comment } ]   (optional)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.qb_rider_review_tags()
RETURNS TEXT[] LANGUAGE sql IMMUTABLE AS $$
    SELECT ARRAY['on_time', 'polite', 'careful_handling', 'followed_instructions',
                 'late', 'rude', 'damaged_items', 'didnt_follow_instructions']
$$;

CREATE OR REPLACE FUNCTION public.submit_order_review(p_order_id UUID, p_rider JSONB DEFAULT NULL, p_products JSONB DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    o public.orders%ROWTYPE;
    rr public.rider_reviews%ROWTYPE;
    pr public.product_reviews%ROWTYPE;
    it public.order_items%ROWTYPE;
    el JSONB;
    v_rating INT;
    v_tags TEXT[];
    v_comment TEXT;
BEGIN
    IF auth.uid() IS NULL THEN RAISE EXCEPTION 'SIGN_IN_REQUIRED'; END IF;
    SELECT * INTO o FROM public.orders WHERE id = p_order_id;
    IF NOT FOUND OR o.user_id IS DISTINCT FROM auth.uid() THEN
        RAISE EXCEPTION 'NOT_YOUR_ORDER';
    END IF;
    IF o.order_status::TEXT <> 'delivered' OR o.delivered_at IS NULL THEN
        RAISE EXCEPTION 'REVIEW_NOT_ALLOWED' USING DETAIL = 'You can rate an order once it has been delivered.';
    END IF;

    -- Delivery partner
    IF p_rider IS NOT NULL AND jsonb_typeof(p_rider) = 'object' THEN
        IF o.rider_id IS NULL THEN
            RAISE EXCEPTION 'REVIEW_NOT_ALLOWED' USING DETAIL = 'This order has no delivery partner to rate.';
        END IF;
        v_rating := (p_rider->>'rating')::INT;
        IF v_rating IS NULL OR v_rating NOT BETWEEN 1 AND 5 THEN
            RAISE EXCEPTION 'INVALID_RATING' USING DETAIL = 'Choose 1 to 5 stars.';
        END IF;
        SELECT COALESCE(array_agg(DISTINCT tg.tag ORDER BY tg.tag), ARRAY[]::TEXT[]) INTO v_tags
          FROM jsonb_array_elements_text(COALESCE(p_rider->'tags', '[]'::JSONB)) AS tg(tag);
        IF NOT v_tags <@ public.qb_rider_review_tags() THEN
            RAISE EXCEPTION 'INVALID_TAG';
        END IF;
        v_comment := NULLIF(TRIM(p_rider->>'comment'), '');

        SELECT * INTO rr FROM public.rider_reviews WHERE order_id = o.id FOR UPDATE;
        IF FOUND THEN
            IF NOW() > rr.created_at + INTERVAL '24 hours' THEN
                RAISE EXCEPTION 'REVIEW_LOCKED' USING DETAIL = 'Reviews can be edited for 24 hours after you submit them.';
            END IF;
            UPDATE public.rider_reviews SET rating = v_rating, tags = v_tags, comment = v_comment, updated_at = NOW()
             WHERE id = rr.id;
        ELSE
            IF NOW() > o.delivered_at + INTERVAL '7 days' THEN
                RAISE EXCEPTION 'REVIEW_WINDOW_CLOSED' USING DETAIL = 'Orders can be rated within 7 days of delivery.';
            END IF;
            INSERT INTO public.rider_reviews (order_id, rider_id, customer_id, rating, tags, comment)
            VALUES (o.id, o.rider_id, auth.uid(), v_rating, v_tags, v_comment);
        END IF;
    END IF;

    -- Products (matched to the order's lines by variant)
    IF p_products IS NOT NULL AND jsonb_typeof(p_products) = 'array' THEN
        FOR el IN SELECT * FROM jsonb_array_elements(p_products) LOOP
            v_rating := (el->>'rating')::INT;
            IF v_rating IS NULL OR v_rating NOT BETWEEN 1 AND 5 THEN
                RAISE EXCEPTION 'INVALID_RATING' USING DETAIL = 'Choose 1 to 5 stars.';
            END IF;
            SELECT * INTO it FROM public.order_items
             WHERE order_id = o.id
               AND variant_id = CASE WHEN el->>'variant_id' ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
                                     THEN (el->>'variant_id')::UUID END
             LIMIT 1;
            IF NOT FOUND THEN
                RAISE EXCEPTION 'NOT_IN_ORDER' USING DETAIL = 'You can only review products from this order.';
            END IF;
            v_comment := NULLIF(TRIM(el->>'comment'), '');

            SELECT * INTO pr FROM public.product_reviews WHERE order_item_id = it.id FOR UPDATE;
            IF FOUND THEN
                IF NOW() > pr.created_at + INTERVAL '24 hours' THEN
                    RAISE EXCEPTION 'REVIEW_LOCKED' USING DETAIL = 'Reviews can be edited for 24 hours after you submit them.';
                END IF;
                UPDATE public.product_reviews SET rating = v_rating, comment = v_comment, updated_at = NOW()
                 WHERE id = pr.id;
            ELSE
                IF NOW() > o.delivered_at + INTERVAL '7 days' THEN
                    RAISE EXCEPTION 'REVIEW_WINDOW_CLOSED' USING DETAIL = 'Orders can be rated within 7 days of delivery.';
                END IF;
                INSERT INTO public.product_reviews (order_item_id, order_id, product_id, variant_id, customer_id, rating, comment)
                VALUES (it.id, o.id, it.product_id, it.variant_id, auth.uid(), v_rating, v_comment);
            END IF;
        END LOOP;
    END IF;

    RETURN public.my_order_review(p_order_id);
END;
$$;

-- What the customer has submitted for an order, and whether they can still
-- add or edit it.
CREATE OR REPLACE FUNCTION public.my_order_review(p_order_id UUID)
RETURNS JSONB
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    o public.orders%ROWTYPE;
    rr public.rider_reviews%ROWTYPE;
BEGIN
    IF auth.uid() IS NULL THEN RAISE EXCEPTION 'SIGN_IN_REQUIRED'; END IF;
    SELECT * INTO o FROM public.orders WHERE id = p_order_id;
    IF NOT FOUND OR o.user_id IS DISTINCT FROM auth.uid() THEN
        RAISE EXCEPTION 'NOT_YOUR_ORDER';
    END IF;
    SELECT * INTO rr FROM public.rider_reviews WHERE order_id = o.id;
    RETURN jsonb_build_object(
        'order_id', o.id,
        'delivered_at', o.delivered_at,
        'can_review', o.order_status::TEXT = 'delivered' AND o.delivered_at IS NOT NULL
                       AND NOW() <= o.delivered_at + INTERVAL '7 days',
        'review_deadline', o.delivered_at + INTERVAL '7 days',
        'has_rider', o.rider_id IS NOT NULL,
        'rider_name', o.rider_name,
        'rider', CASE WHEN rr.id IS NULL THEN NULL ELSE jsonb_build_object(
            'rating', rr.rating, 'tags', to_jsonb(rr.tags), 'comment', rr.comment,
            'created_at', rr.created_at, 'editable_until', rr.created_at + INTERVAL '24 hours',
            'editable', NOW() <= rr.created_at + INTERVAL '24 hours', 'hidden', rr.is_hidden) END,
        'products', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'variant_id', pr.variant_id, 'product_id', pr.product_id, 'rating', pr.rating, 'comment', pr.comment,
                'created_at', pr.created_at, 'editable_until', pr.created_at + INTERVAL '24 hours',
                'editable', NOW() <= pr.created_at + INTERVAL '24 hours', 'hidden', pr.is_hidden)
                ORDER BY pr.created_at)
            FROM public.product_reviews pr WHERE pr.order_id = o.id), '[]'::JSONB)
    );
END;
$$;

REVOKE ALL ON FUNCTION public.submit_order_review(UUID, JSONB, JSONB) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.submit_order_review(UUID, JSONB, JSONB) TO authenticated;
REVOKE ALL ON FUNCTION public.my_order_review(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.my_order_review(UUID) TO authenticated;

-- ---------------------------------------------------------------------------
-- 4. Rider: own feedback, without customer names or written comments
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.my_rider_feedback()
RETURNS JSONB
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    v_rider UUID := public.current_rider_id();
BEGIN
    IF v_rider IS NULL THEN RAISE EXCEPTION 'NOT_A_RIDER'; END IF;
    RETURN jsonb_build_object(
        'rating', (SELECT rating FROM public.delivery_partners WHERE id = v_rider),
        'rating_count', (SELECT rating_count FROM public.delivery_partners WHERE id = v_rider),
        'stars', (SELECT jsonb_object_agg(s::TEXT, COALESCE(c, 0)) FROM generate_series(1, 5) s
                  LEFT JOIN (SELECT rating, COUNT(*) c FROM public.rider_reviews
                              WHERE rider_id = v_rider AND NOT is_hidden GROUP BY rating) x ON x.rating = s),
        'tags', COALESCE((SELECT jsonb_object_agg(tag, n) FROM (
                    SELECT unnest(tags) tag, COUNT(*) n FROM public.rider_reviews
                     WHERE rider_id = v_rider AND NOT is_hidden GROUP BY 1) t), '{}'::JSONB),
        'recent', COALESCE((SELECT jsonb_agg(jsonb_build_object('rating', rating, 'tags', to_jsonb(tags), 'date', created_at::DATE)
                                ORDER BY created_at DESC)
                    FROM (SELECT rating, tags, created_at FROM public.rider_reviews
                           WHERE rider_id = v_rider AND NOT is_hidden ORDER BY created_at DESC LIMIT 10) r), '[]'::JSONB)
    );
END;
$$;
REVOKE ALL ON FUNCTION public.my_rider_feedback() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.my_rider_feedback() TO authenticated;

-- ---------------------------------------------------------------------------
-- 5. Staff: hide / restore abusive reviews (hidden reviews do not count)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.set_review_hidden(p_kind TEXT, p_review_id UUID, p_hidden BOOLEAN, p_reason TEXT DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    v_row JSONB;
BEGIN
    IF NOT public.is_order_staff() THEN RAISE EXCEPTION 'NOT_AUTHORISED'; END IF;
    IF p_hidden AND NULLIF(TRIM(p_reason), '') IS NULL THEN
        RAISE EXCEPTION 'REASON_REQUIRED' USING DETAIL = 'Give a reason for hiding this review.';
    END IF;
    IF p_kind = 'rider' THEN
        UPDATE public.rider_reviews SET is_hidden = p_hidden,
            hidden_reason = CASE WHEN p_hidden THEN TRIM(p_reason) END,
            hidden_by = CASE WHEN p_hidden THEN auth.uid() END,
            hidden_at = CASE WHEN p_hidden THEN NOW() END
        WHERE id = p_review_id RETURNING to_jsonb(rider_reviews.*) INTO v_row;
    ELSIF p_kind = 'product' THEN
        UPDATE public.product_reviews SET is_hidden = p_hidden,
            hidden_reason = CASE WHEN p_hidden THEN TRIM(p_reason) END,
            hidden_by = CASE WHEN p_hidden THEN auth.uid() END,
            hidden_at = CASE WHEN p_hidden THEN NOW() END
        WHERE id = p_review_id RETURNING to_jsonb(product_reviews.*) INTO v_row;
    ELSE
        RAISE EXCEPTION 'INVALID_KIND';
    END IF;
    IF v_row IS NULL THEN RAISE EXCEPTION 'UNKNOWN_REVIEW'; END IF;
    RETURN v_row;
END;
$$;
REVOKE ALL ON FUNCTION public.set_review_hidden(TEXT, UUID, BOOLEAN, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_review_hidden(TEXT, UUID, BOOLEAN, TEXT) TO authenticated;

-- Staff review list with order and product context (one call for the page).
CREATE OR REPLACE VIEW public.admin_reviews WITH (security_barrier = true) AS
SELECT 'rider'::TEXT AS kind, r.id, r.order_id, o.order_number, r.rating, r.tags, r.comment,
       r.is_hidden, r.hidden_reason, r.created_at, r.updated_at,
       r.rider_id, dp.name AS subject_name, NULL::UUID AS product_id,
       (SELECT t.ticket_number FROM public.support_tickets t WHERE t.source_kind = 'rider_review' AND t.source_id = r.id) AS ticket_number
FROM public.rider_reviews r
JOIN public.orders o ON o.id = r.order_id
LEFT JOIN public.delivery_partners dp ON dp.id = r.rider_id
WHERE public.is_order_staff()
UNION ALL
SELECT 'product', r.id, r.order_id, o.order_number, r.rating, ARRAY[]::TEXT[], r.comment,
       r.is_hidden, r.hidden_reason, r.created_at, r.updated_at,
       NULL::UUID, p.name || COALESCE(' · ' || pv.unit, ''), r.product_id,
       (SELECT t.ticket_number FROM public.support_tickets t WHERE t.source_kind = 'product_review' AND t.source_id = r.id)
FROM public.product_reviews r
JOIN public.orders o ON o.id = r.order_id
JOIN public.products p ON p.id = r.product_id
LEFT JOIN public.product_variants pv ON pv.id = r.variant_id
WHERE public.is_order_staff();
REVOKE ALL ON public.admin_reviews FROM PUBLIC, anon;
GRANT SELECT ON public.admin_reviews TO authenticated;

-- Live updates for the Admin Reviews page and product ratings.
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime') THEN
        IF NOT EXISTS (SELECT 1 FROM pg_publication_tables WHERE pubname = 'supabase_realtime'
                       AND schemaname = 'public' AND tablename = 'product_reviews') THEN
            ALTER PUBLICATION supabase_realtime ADD TABLE public.product_reviews;
        END IF;
        IF NOT EXISTS (SELECT 1 FROM pg_publication_tables WHERE pubname = 'supabase_realtime'
                       AND schemaname = 'public' AND tablename = 'rider_reviews') THEN
            ALTER PUBLICATION supabase_realtime ADD TABLE public.rider_reviews;
        END IF;
    END IF;
END $$;
