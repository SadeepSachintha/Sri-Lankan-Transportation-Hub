-- ============================================================================
-- LankaTransit Hub - Security Hardening & Least-Privilege RLS Migration
-- ============================================================================
-- Covers:
--   1. Schema completeness & input integrity CHECK constraints
--   2. Dedicated operator role mapping table (public.operators)
--   3. Mandatory RLS (+ FORCE ROW LEVEL SECURITY) on all public tables
--   4. Removal of overly permissive USING (true) / WITH CHECK (true) policies
--   5. Hardened SECURITY DEFINER RPCs (SET search_path = public, pg_temp)
--   6. Ready-to-enable Storage bucket policy template (5 MB limit, MIME allowlist)
-- ============================================================================

-- 1. Core Tables & Schema Alignment
CREATE TABLE IF NOT EXISTS public.bookings (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  passenger_name text NOT NULL DEFAULT 'Guest Explorer',
  journey_id text NOT NULL DEFAULT '',
  vehicle_name text NOT NULL,
  origin text NOT NULL,
  destination text NOT NULL,
  travel_date text NOT NULL,
  cabin_class text NOT NULL,
  seats text[] NOT NULL,
  total_fare integer NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.bookings
  ADD COLUMN IF NOT EXISTS journey_id text NOT NULL DEFAULT '';

ALTER TABLE public.bookings
  ALTER COLUMN passenger_name SET DEFAULT 'Guest Explorer';

ALTER TABLE public.bookings
  DROP CONSTRAINT IF EXISTS bookings_total_fare_check,
  DROP CONSTRAINT IF EXISTS bookings_cabin_class_check,
  DROP CONSTRAINT IF EXISTS bookings_seats_len_check,
  DROP CONSTRAINT IF EXISTS bookings_passenger_name_len_check,
  DROP CONSTRAINT IF EXISTS bookings_travel_date_format_check,
  DROP CONSTRAINT IF EXISTS bookings_origin_dest_diff_check;

ALTER TABLE public.bookings
  ADD CONSTRAINT bookings_total_fare_check CHECK (total_fare > 0 AND total_fare <= 500000),
  ADD CONSTRAINT bookings_cabin_class_check CHECK (cabin_class IN ('1st', '2nd', '3rd')),
  ADD CONSTRAINT bookings_seats_len_check CHECK (coalesce(array_length(seats, 1), 0) BETWEEN 1 AND 10),
  ADD CONSTRAINT bookings_passenger_name_len_check CHECK (char_length(btrim(passenger_name)) BETWEEN 1 AND 120),
  ADD CONSTRAINT bookings_travel_date_format_check CHECK (travel_date ~ '^\d{4}-\d{2}-\d{2}$'),
  ADD CONSTRAINT bookings_origin_dest_diff_check CHECK (char_length(btrim(origin)) > 0 AND char_length(btrim(destination)) > 0 AND origin <> destination);

CREATE TABLE IF NOT EXISTS public.route_status (
  route_name text PRIMARY KEY,
  status text NOT NULL DEFAULT 'Active',
  reason text NOT NULL DEFAULT '',
  updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.route_status
  DROP CONSTRAINT IF EXISTS route_status_status_check;

ALTER TABLE public.route_status
  ADD CONSTRAINT route_status_status_check CHECK (status IN ('Active', 'Suspended'));

-- Seed initial status configurations idempotently
INSERT INTO public.route_status (route_name, status, reason) VALUES
  ('Main Line', 'Suspended', 'Ditwa Landslide block at Rambukkana'),
  ('Coastal Line', 'Active', ''),
  ('Northern Line', 'Active', '')
ON CONFLICT (route_name) DO NOTHING;

-- Dedicated operator allowlist table (prevents arbitrary authenticated signups from gaining admin rights)
CREATE TABLE IF NOT EXISTS public.operators (
  user_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now()
);

-- 2. Enable & Force Row Level Security on EVERY public table
ALTER TABLE public.bookings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.bookings FORCE ROW LEVEL SECURITY;

ALTER TABLE public.route_status ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.route_status FORCE ROW LEVEL SECURITY;

ALTER TABLE public.operators ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.operators FORCE ROW LEVEL SECURITY;

-- 3. Operator Verification Helper
CREATE OR REPLACE FUNCTION public.is_operator()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT
    auth.role() = 'authenticated'
    AND (
      (auth.jwt() -> 'app_metadata' ->> 'role') = 'operator'
      OR EXISTS (
        SELECT 1
        FROM public.operators o
        WHERE o.user_id = auth.uid()
      )
    );
$$;

REVOKE ALL ON FUNCTION public.is_operator() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_operator() TO authenticated;

-- 4. Drop Legacy Overly-Permissive Policies
DROP POLICY IF EXISTS "Allow authenticated read/write bookings" ON public.bookings;
DROP POLICY IF EXISTS "Allow guest insert bookings" ON public.bookings;
DROP POLICY IF EXISTS "Operators can select bookings" ON public.bookings;
DROP POLICY IF EXISTS "Operators can update bookings" ON public.bookings;
DROP POLICY IF EXISTS "Operators can delete bookings" ON public.bookings;
DROP POLICY IF EXISTS "Validated guest booking insert" ON public.bookings;

DROP POLICY IF EXISTS "Allow public read access" ON public.route_status;
DROP POLICY IF EXISTS "Allow authenticated write access" ON public.route_status;
DROP POLICY IF EXISTS "Public read route status" ON public.route_status;
DROP POLICY IF EXISTS "Operators can insert route status" ON public.route_status;
DROP POLICY IF EXISTS "Operators can update route status" ON public.route_status;
DROP POLICY IF EXISTS "Operators can delete route status" ON public.route_status;

DROP POLICY IF EXISTS "Operators can read own record" ON public.operators;

-- 5. Least-Privilege RLS Policies

-- 5a. public.operators: users can only inspect their own membership row; no client writes
CREATE POLICY "Operators can read own record"
  ON public.operators
  FOR SELECT
  TO authenticated
  USING (auth.uid() = user_id);

-- 5b. public.bookings: only verified operators can read/update/delete rows directly;
--     guests insert via RPC or validated insert (no anon SELECT / UPDATE / DELETE)
CREATE POLICY "Operators can select bookings"
  ON public.bookings
  FOR SELECT
  TO authenticated
  USING (public.is_operator());

CREATE POLICY "Operators can update bookings"
  ON public.bookings
  FOR UPDATE
  TO authenticated
  USING (public.is_operator())
  WITH CHECK (public.is_operator());

CREATE POLICY "Operators can delete bookings"
  ON public.bookings
  FOR DELETE
  TO authenticated
  USING (public.is_operator());

CREATE POLICY "Validated guest booking insert"
  ON public.bookings
  FOR INSERT
  TO anon, authenticated
  WITH CHECK (
    char_length(btrim(passenger_name)) BETWEEN 1 AND 120
    AND char_length(btrim(journey_id)) BETWEEN 1 AND 40
    AND char_length(btrim(vehicle_name)) BETWEEN 1 AND 120
    AND char_length(btrim(origin)) BETWEEN 1 AND 80
    AND char_length(btrim(destination)) BETWEEN 1 AND 80
    AND origin <> destination
    AND travel_date ~ '^\d{4}-\d{2}-\d{2}$'
    AND cabin_class IN ('1st', '2nd', '3rd')
    AND coalesce(array_length(seats, 1), 0) BETWEEN 1 AND 10
    AND total_fare > 0
    AND total_fare <= 500000
  );

-- 5c. public.route_status: public read for live status; operator-only mutations
CREATE POLICY "Public read route status"
  ON public.route_status
  FOR SELECT
  TO anon, authenticated
  USING (true);

CREATE POLICY "Operators can insert route status"
  ON public.route_status
  FOR INSERT
  TO authenticated
  WITH CHECK (public.is_operator() AND status IN ('Active', 'Suspended'));

CREATE POLICY "Operators can update route status"
  ON public.route_status
  FOR UPDATE
  TO authenticated
  USING (public.is_operator())
  WITH CHECK (public.is_operator() AND status IN ('Active', 'Suspended'));

CREATE POLICY "Operators can delete route status"
  ON public.route_status
  FOR DELETE
  TO authenticated
  USING (public.is_operator());

-- 6. Hardened SECURITY DEFINER RPC Functions

-- Lookup a single booking only when caller holds its 128-bit UUID
CREATE OR REPLACE FUNCTION public.get_booking_by_id(booking_id uuid)
RETURNS SETOF public.bookings
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT * FROM public.bookings WHERE id = booking_id;
$$;

REVOKE ALL ON FUNCTION public.get_booking_by_id(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_booking_by_id(uuid) TO anon, authenticated;

-- Cancel a single booking only when caller holds its 128-bit UUID
CREATE OR REPLACE FUNCTION public.cancel_booking_by_id(booking_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  DELETE FROM public.bookings WHERE id = booking_id;
  RETURN FOUND;
END;
$$;

REVOKE ALL ON FUNCTION public.cancel_booking_by_id(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.cancel_booking_by_id(uuid) TO anon, authenticated;

-- Return only occupied seat codes for a journey/date (exposes zero PII or booking UUIDs)
CREATE OR REPLACE FUNCTION public.get_occupied_seats(p_journey_id text, p_travel_date text)
RETURNS TABLE(seat text)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT DISTINCT unnest(b.seats) AS seat
  FROM public.bookings b
  WHERE b.journey_id = p_journey_id
    AND b.travel_date = p_travel_date;
$$;

REVOKE ALL ON FUNCTION public.get_occupied_seats(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_occupied_seats(text, text) TO anon, authenticated;

-- Create a guest booking safely and return only its UUID (prevents double-booking and avoids needing anon SELECT)
CREATE OR REPLACE FUNCTION public.create_guest_booking(
  p_journey_id text,
  p_vehicle_name text,
  p_origin text,
  p_destination text,
  p_travel_date text,
  p_cabin_class text,
  p_seats text[],
  p_total_fare integer,
  p_passenger_name text DEFAULT 'Guest Explorer'
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_booking_id uuid;
  v_conflict boolean;
BEGIN
  IF char_length(btrim(coalesce(p_passenger_name, ''))) NOT BETWEEN 1 AND 120 THEN
    RAISE EXCEPTION 'Invalid passenger name';
  END IF;
  IF char_length(btrim(coalesce(p_journey_id, ''))) NOT BETWEEN 1 AND 40 THEN
    RAISE EXCEPTION 'Invalid journey id';
  END IF;
  IF coalesce(p_travel_date, '') !~ '^\d{4}-\d{2}-\d{2}$' THEN
    RAISE EXCEPTION 'Invalid travel date';
  END IF;
  IF p_cabin_class NOT IN ('1st', '2nd', '3rd') THEN
    RAISE EXCEPTION 'Invalid cabin class';
  END IF;
  IF coalesce(array_length(p_seats, 1), 0) NOT BETWEEN 1 AND 10 THEN
    RAISE EXCEPTION 'Invalid seat selection count';
  END IF;
  IF p_total_fare IS NULL OR p_total_fare <= 0 OR p_total_fare > 500000 THEN
    RAISE EXCEPTION 'Invalid total fare';
  END IF;

  -- Serialize concurrent bookings on the same journey/date
  PERFORM pg_advisory_xact_lock(hashtext(p_journey_id || ':' || p_travel_date));

  SELECT EXISTS (
    SELECT 1
    FROM public.bookings b
    WHERE b.journey_id = p_journey_id
      AND b.travel_date = p_travel_date
      AND b.seats && p_seats
  ) INTO v_conflict;

  IF v_conflict THEN
    RAISE EXCEPTION 'One or more selected seats are already occupied';
  END IF;

  INSERT INTO public.bookings (
    passenger_name,
    journey_id,
    vehicle_name,
    origin,
    destination,
    travel_date,
    cabin_class,
    seats,
    total_fare
  ) VALUES (
    btrim(p_passenger_name),
    btrim(p_journey_id),
    btrim(p_vehicle_name),
    btrim(p_origin),
    btrim(p_destination),
    p_travel_date,
    p_cabin_class,
    p_seats,
    p_total_fare
  )
  RETURNING id INTO v_booking_id;

  RETURN v_booking_id;
END;
$$;

REVOKE ALL ON FUNCTION public.create_guest_booking(text, text, text, text, text, text, text[], integer, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.create_guest_booking(text, text, text, text, text, text, text[], integer, text) TO anon, authenticated;

-- 7. Supabase Storage Hardening Template (No Storage buckets are currently used)
-- If adding ticket PDF/receipt uploads in the future, enforce bucket size/MIME caps
-- and owner-scoped path policies (<user_id>/<filename>):
--
-- INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
-- VALUES (
--   'ticket-receipts',
--   'ticket-receipts',
--   false,
--   5242880, -- 5 MB
--   ARRAY['application/pdf', 'image/png', 'image/jpeg']
-- )
-- ON CONFLICT (id) DO UPDATE
-- SET public = false,
--     file_size_limit = EXCLUDED.file_size_limit,
--     allowed_mime_types = EXCLUDED.allowed_mime_types;
--
-- CREATE POLICY "Users read own receipts"
--   ON storage.objects FOR SELECT TO authenticated
--   USING (bucket_id = 'ticket-receipts' AND (storage.foldername(name))[1] = auth.uid()::text);
--
-- CREATE POLICY "Users upload own receipts"
--   ON storage.objects FOR INSERT TO authenticated
--   WITH CHECK (bucket_id = 'ticket-receipts' AND (storage.foldername(name))[1] = auth.uid()::text);
--
-- CREATE POLICY "Users delete own receipts"
--   ON storage.objects FOR DELETE TO authenticated
--   USING (bucket_id = 'ticket-receipts' AND (storage.foldername(name))[1] = auth.uid()::text);
