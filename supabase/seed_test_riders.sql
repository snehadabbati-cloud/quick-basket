-- ============================================================================
-- OPTIONAL (development / testing only): register the built-in test riders
--
-- Riders now sign in with real Supabase phone OTP, and the database links the
-- login to the delivery partner with the same number (link_rider_account).
-- To test the rider app without real SMS:
--
--   1. Run this script in the Supabase SQL editor.
--   2. Supabase Dashboard > Authentication > Sign In / Providers > Phone >
--      "Test Phone Numbers and OTPs" (phone provider must be enabled), add:
--          919876543210=123456
--          919876543211=123456
--          919876543212=123456
--   3. In the rider app, sign in with 9876543210 (Ramesh), 9876543211
--      (Suresh) or 9876543212 (Vikram) and OTP 123456.
--
-- Do not run this on a production project. Safe to re-run.
-- ============================================================================
INSERT INTO public.delivery_partners (id, name, phone, vehicle_number, vehicle_type, status, rating, total_deliveries)
SELECT v.id::uuid, v.name, v.phone, v.vehicle, v.vtype, 'offline', 5.0, 0
FROM (VALUES
    (md5('qb-test-rider:rider-001'), 'Ramesh Kumar', '+91 98765 43210', 'TS 08 AB 1234', 'bike'),
    (md5('qb-test-rider:rider-002'), 'Suresh Reddy', '+91 98765 43211', 'TS 08 CD 5678', 'scooter'),
    (md5('qb-test-rider:rider-003'), 'Vikram Rao',   '+91 98765 43212', 'TS 08 EF 9012', 'ev')
) AS v(id, name, phone, vehicle, vtype)
WHERE NOT EXISTS (
    SELECT 1 FROM public.delivery_partners dp
    WHERE public.qb_phone10(dp.phone) = public.qb_phone10(v.phone)
);
