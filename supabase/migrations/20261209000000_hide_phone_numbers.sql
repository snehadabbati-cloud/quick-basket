-- ============================================================================
-- QUICK BASKET: Phase 5 - Customers and riders never see each other's number
--
-- Without a paid call-masking service, customer and rider talk through the
-- in-app chat (Phase 4) or through the store. This migration makes sure the
-- database never hands one side the other's phone number:
--
--   * orders.rider_phone is no longer stored. Customers can read their own
--     orders, so a rider's number kept there was visible to the customer.
--     Staff look the number up in delivery_partners (staff-only) instead.
--   * Customers cannot read delivery_partners, and riders cannot read
--     customers' profiles or addresses (unchanged; checked by the tests).
--
-- Safe to run more than once.
-- ============================================================================

-- Never keep the rider's phone on the order row.
CREATE OR REPLACE FUNCTION public.qb_orders_hide_rider_phone()
RETURNS TRIGGER
LANGUAGE plpgsql SET search_path = public
AS $$
BEGIN
    NEW.rider_phone := NULL;
    RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS qb_orders_hide_rider_phone ON public.orders;
CREATE TRIGGER qb_orders_hide_rider_phone
    BEFORE INSERT OR UPDATE OF rider_phone ON public.orders
    FOR EACH ROW
    WHEN (NEW.rider_phone IS NOT NULL)
    EXECUTE FUNCTION public.qb_orders_hide_rider_phone();

-- Remove the numbers already stored.
UPDATE public.orders SET rider_phone = NULL WHERE rider_phone IS NOT NULL;
