-- ============================================================
-- M-BizLipa
-- Migration 049: Bookings and Appointments
-- File: supabase/migrations/049_bookings_and_appointments.sql
--
-- REVIEW DRAFT ONLY.
-- Do not execute until reviewed against the live schema,
-- tested on a separate database, and backed up.
--
-- Requires:
--   - public.accounts
--   - public.profiles (user_id, account_id)
--   - public.contacts (id, account_id)
--   - public.invoices (id, account_id) from Migration 048
--   - public.is_account_member(uuid, account_role_enum)
--   - auth.users and Supabase auth functions
--
-- Design:
--   - Service and appointment businesses
--   - Required staff assignment
--   - WhatsApp, web and manual booking sources
--   - Staff approval or automatic confirmation
--   - Optional deposits linked to Migration 048 invoices
--   - Ten-minute pending booking hold
--   - Africa/Nairobi default timezone
-- ============================================================

BEGIN;

-- ============================================================
-- 0. SUPPORTING ACCOUNT-SAFE KEYS
-- ============================================================

-- profiles.user_id is already unique in the existing schema.
-- This composite index permits account-safe staff foreign keys.
CREATE UNIQUE INDEX IF NOT EXISTS
  idx_profiles_user_account_unique
ON public.profiles (user_id, account_id);

-- ============================================================
-- 1. BOOKING SETTINGS
-- ============================================================

CREATE TABLE public.booking_settings (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),

  account_id uuid NOT NULL UNIQUE
    REFERENCES public.accounts(id) ON DELETE RESTRICT,

  timezone text NOT NULL DEFAULT 'Africa/Nairobi',

  public_booking_enabled boolean NOT NULL DEFAULT false,

  public_booking_slug text UNIQUE,

  confirmation_mode text NOT NULL DEFAULT 'staff_approval'
    CHECK (
      confirmation_mode IN ('staff_approval', 'automatic')
    ),

  minimum_notice_minutes integer NOT NULL DEFAULT 60
    CHECK (minimum_notice_minutes >= 0),

  maximum_advance_days integer NOT NULL DEFAULT 60
    CHECK (maximum_advance_days BETWEEN 1 AND 365),

  cancellation_notice_hours integer NOT NULL DEFAULT 24
    CHECK (cancellation_notice_hours >= 0),

  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),

  CONSTRAINT booking_settings_slug_format_check
    CHECK (
      public_booking_slug IS NULL
      OR public_booking_slug ~ '^[a-z0-9-]{3,60}$'
    ),

  CONSTRAINT booking_settings_public_slug_check
    CHECK (
      public_booking_enabled = false
      OR public_booking_slug IS NOT NULL
    )
);

CREATE OR REPLACE FUNCTION public.validate_booking_settings()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_catalog.pg_timezone_names tz
    WHERE tz.name = NEW.timezone
  ) THEN
    RAISE EXCEPTION 'Invalid booking timezone: %', NEW.timezone;
  END IF;

  NEW.updated_at := pg_catalog.now();

  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_validate_booking_settings
BEFORE INSERT OR UPDATE ON public.booking_settings
FOR EACH ROW
EXECUTE FUNCTION public.validate_booking_settings();


-- ============================================================
-- 2. BOOKING SERVICES
-- ============================================================

CREATE TABLE public.booking_services (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),

  account_id uuid NOT NULL
    REFERENCES public.accounts(id) ON DELETE RESTRICT,

  name text NOT NULL
    CHECK (length(trim(name)) BETWEEN 1 AND 150),

  description text,

  duration_minutes integer NOT NULL
    CHECK (duration_minutes BETWEEN 5 AND 1440),

  buffer_minutes integer NOT NULL DEFAULT 0
    CHECK (buffer_minutes BETWEEN 0 AND 1440),

  price_kes numeric(12,2) NOT NULL DEFAULT 0
    CHECK (price_kes >= 0),

  deposit_required boolean NOT NULL DEFAULT false,

  deposit_amount_kes numeric(12,2),

  is_active boolean NOT NULL DEFAULT true,

  sort_order integer NOT NULL DEFAULT 0,

  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),

  UNIQUE (id, account_id),

  CONSTRAINT booking_services_deposit_check
    CHECK (
      (
        deposit_required = false
        AND deposit_amount_kes IS NULL
      )
      OR
      (
        deposit_required = true
        AND deposit_amount_kes IS NOT NULL
        AND deposit_amount_kes > 0
        AND deposit_amount_kes <= price_kes
      )
    )
);

CREATE INDEX idx_booking_services_account_active
  ON public.booking_services (account_id, is_active, sort_order);


-- ============================================================
-- 3. SERVICE-TO-STAFF ELIGIBILITY
-- ============================================================

CREATE TABLE public.booking_service_staff (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),

  account_id uuid NOT NULL
    REFERENCES public.accounts(id) ON DELETE RESTRICT,

  service_id uuid NOT NULL,

  staff_user_id uuid NOT NULL,

  is_active boolean NOT NULL DEFAULT true,

  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),

  CONSTRAINT booking_service_staff_service_fk
    FOREIGN KEY (service_id, account_id)
    REFERENCES public.booking_services(id, account_id)
    ON DELETE RESTRICT,

  CONSTRAINT booking_service_staff_profile_fk
    FOREIGN KEY (staff_user_id, account_id)
    REFERENCES public.profiles(user_id, account_id)
    ON DELETE RESTRICT,

  UNIQUE (account_id, service_id, staff_user_id)
);

CREATE INDEX idx_booking_service_staff_lookup
  ON public.booking_service_staff
    (account_id, service_id, staff_user_id)
  WHERE is_active = true;


-- ============================================================
-- 4. WEEKLY STAFF AVAILABILITY
-- Multiple shifts per weekday are supported.
-- Example: Monday 08:00-12:00 and 14:00-18:00.
-- ============================================================

CREATE TABLE public.booking_availability (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),

  account_id uuid NOT NULL
    REFERENCES public.accounts(id) ON DELETE RESTRICT,

  staff_user_id uuid NOT NULL,

  day_of_week integer NOT NULL
    CHECK (day_of_week BETWEEN 0 AND 6),

  start_time time NOT NULL,
  end_time time NOT NULL,

  is_active boolean NOT NULL DEFAULT true,

  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),

  CONSTRAINT booking_availability_staff_fk
    FOREIGN KEY (staff_user_id, account_id)
    REFERENCES public.profiles(user_id, account_id)
    ON DELETE RESTRICT,

  CONSTRAINT booking_availability_time_check
    CHECK (start_time < end_time)
);

CREATE INDEX idx_booking_availability_staff_day
  ON public.booking_availability
    (account_id, staff_user_id, day_of_week)
  WHERE is_active = true;


-- ============================================================
-- 5. DATED AVAILABILITY EXCEPTIONS
--
-- is_available = false:
--   Blocks the specified time. Both times NULL means all day.
--
-- is_available = true:
--   Adds an availability window. Both times NULL means all day.
--
-- Additional availability does not override unavailable periods.
-- Overlapping exception records for the same staff/date are rejected.
-- ============================================================

CREATE TABLE public.booking_exceptions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),

  account_id uuid NOT NULL
    REFERENCES public.accounts(id) ON DELETE RESTRICT,

  staff_user_id uuid NOT NULL,

  exception_date date NOT NULL,

  is_available boolean NOT NULL DEFAULT false,

  start_time time,
  end_time time,

  reason text,

  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),

  CONSTRAINT booking_exceptions_staff_fk
    FOREIGN KEY (staff_user_id, account_id)
    REFERENCES public.profiles(user_id, account_id)
    ON DELETE RESTRICT,

  CONSTRAINT booking_exceptions_time_pair_check
    CHECK (
      (start_time IS NULL AND end_time IS NULL)
      OR
      (
        start_time IS NOT NULL
        AND end_time IS NOT NULL
        AND start_time < end_time
      )
    )
);

CREATE INDEX idx_booking_exceptions_staff_date
  ON public.booking_exceptions
    (account_id, staff_user_id, exception_date);


-- ============================================================
-- 6. BOOKINGS
-- ============================================================

CREATE TABLE public.bookings (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),

  account_id uuid NOT NULL
    REFERENCES public.accounts(id) ON DELETE RESTRICT,

  contact_id uuid,

  service_id uuid NOT NULL,

  staff_user_id uuid NOT NULL,

  invoice_id uuid,

  customer_name text NOT NULL
    CHECK (length(trim(customer_name)) BETWEEN 1 AND 150),

  customer_phone text NOT NULL
    CHECK (length(trim(customer_phone)) BETWEEN 5 AND 30),

  customer_email text,

  -- Immutable booking-time service snapshots.
  service_name_snapshot text NOT NULL DEFAULT '',
  price_kes_snapshot numeric(12,2) NOT NULL DEFAULT 0,
  duration_minutes_snapshot integer NOT NULL DEFAULT 0,
  buffer_minutes_snapshot integer NOT NULL DEFAULT 0,
  deposit_required_snapshot boolean NOT NULL DEFAULT false,
  deposit_amount_kes_snapshot numeric(12,2),

  timezone_snapshot text NOT NULL DEFAULT 'Africa/Nairobi',

  starts_at timestamptz NOT NULL,
  ends_at timestamptz NOT NULL,

  status text NOT NULL DEFAULT 'pending'
    CHECK (
      status IN (
        'pending',
        'confirmed',
        'cancelled',
        'completed',
        'no_show'
      )
    ),

  source text NOT NULL
    CHECK (source IN ('whatsapp', 'web', 'manual')),

  hold_expires_at timestamptz,

  customer_notes text,
  internal_notes text,

  created_by_user_id uuid
    REFERENCES auth.users(id) ON DELETE SET NULL,

  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),

  UNIQUE (id, account_id),

  CONSTRAINT bookings_contact_account_fk
    FOREIGN KEY (contact_id, account_id)
    REFERENCES public.contacts(id, account_id)
    ON DELETE RESTRICT,

  CONSTRAINT bookings_service_account_fk
    FOREIGN KEY (service_id, account_id)
    REFERENCES public.booking_services(id, account_id)
    ON DELETE RESTRICT,

  CONSTRAINT bookings_staff_account_fk
    FOREIGN KEY (staff_user_id, account_id)
    REFERENCES public.profiles(user_id, account_id)
    ON DELETE RESTRICT,

  CONSTRAINT bookings_invoice_account_fk
    FOREIGN KEY (invoice_id, account_id)
    REFERENCES public.invoices(id, account_id)
    ON DELETE RESTRICT,

  CONSTRAINT bookings_end_after_start_check
    CHECK (ends_at > starts_at),

  CONSTRAINT bookings_snapshot_duration_check
    CHECK (duration_minutes_snapshot BETWEEN 5 AND 1440),

  CONSTRAINT bookings_snapshot_buffer_check
    CHECK (buffer_minutes_snapshot BETWEEN 0 AND 1440),

  CONSTRAINT bookings_snapshot_price_check
    CHECK (price_kes_snapshot >= 0),

  CONSTRAINT bookings_snapshot_deposit_check
    CHECK (
      (
        deposit_required_snapshot = false
        AND deposit_amount_kes_snapshot IS NULL
      )
      OR
      (
        deposit_required_snapshot = true
        AND deposit_amount_kes_snapshot IS NOT NULL
        AND deposit_amount_kes_snapshot > 0
        AND deposit_amount_kes_snapshot <= price_kes_snapshot
      )
    ),

  CONSTRAINT bookings_pending_hold_check
    CHECK (
      (status = 'pending' AND hold_expires_at IS NOT NULL)
      OR
      (status <> 'pending' AND hold_expires_at IS NULL)
    )
);

CREATE INDEX idx_bookings_account_start
  ON public.bookings (account_id, starts_at);

CREATE INDEX idx_bookings_staff_start
  ON public.bookings (account_id, staff_user_id, starts_at);

CREATE INDEX idx_bookings_account_status
  ON public.bookings (account_id, status);

CREATE INDEX idx_bookings_pending_expiry
  ON public.bookings (hold_expires_at)
  WHERE status = 'pending';


-- ============================================================
-- 7. BOOKING AUDIT EVENTS
-- No direct authenticated writes are permitted.
-- ============================================================

CREATE TABLE public.booking_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),

  account_id uuid NOT NULL
    REFERENCES public.accounts(id) ON DELETE RESTRICT,

  booking_id uuid NOT NULL,

  event_type text NOT NULL
    CHECK (
      event_type IN (
        'created',
        'confirmed',
        'cancelled',
        'completed',
        'no_show',
        'rescheduled',
        'staff_changed',
        'updated'
      )
    ),

  old_values jsonb,
  new_values jsonb,

  actor_user_id uuid
    REFERENCES auth.users(id) ON DELETE SET NULL,

  created_at timestamptz NOT NULL DEFAULT now(),

  CONSTRAINT booking_events_booking_account_fk
    FOREIGN KEY (booking_id, account_id)
    REFERENCES public.bookings(id, account_id)
    ON DELETE RESTRICT
);

CREATE INDEX idx_booking_events_account_booking
  ON public.booking_events (account_id, booking_id, created_at DESC);


-- ============================================================
-- 8. EXCEPTION OVERLAP VALIDATION
-- ============================================================

CREATE OR REPLACE FUNCTION public.validate_booking_exception()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  conflicting_exception uuid;
BEGIN
  SELECT e.id
  INTO conflicting_exception
  FROM public.booking_exceptions e
  WHERE e.account_id = NEW.account_id
    AND e.staff_user_id = NEW.staff_user_id
    AND e.exception_date = NEW.exception_date
    AND e.id IS DISTINCT FROM NEW.id
    AND (
      e.start_time IS NULL
      OR NEW.start_time IS NULL
      OR (
        NEW.start_time < e.end_time
        AND NEW.end_time > e.start_time
      )
    )
  LIMIT 1;

  IF conflicting_exception IS NOT NULL THEN
    RAISE EXCEPTION
      'Overlapping exception already exists for this staff member and date';
  END IF;

  NEW.updated_at := pg_catalog.now();

  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_validate_booking_exception
BEFORE INSERT OR UPDATE ON public.booking_exceptions
FOR EACH ROW
EXECUTE FUNCTION public.validate_booking_exception();


-- ============================================================
-- 9. WEEKLY SHIFT OVERLAP VALIDATION
-- ============================================================

CREATE OR REPLACE FUNCTION public.validate_booking_availability()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  overlapping_shift uuid;
BEGIN
  IF NEW.is_active THEN
    SELECT a.id
    INTO overlapping_shift
    FROM public.booking_availability a
    WHERE a.account_id = NEW.account_id
      AND a.staff_user_id = NEW.staff_user_id
      AND a.day_of_week = NEW.day_of_week
      AND a.is_active = true
      AND a.id IS DISTINCT FROM NEW.id
      AND NEW.start_time < a.end_time
      AND NEW.end_time > a.start_time
    LIMIT 1;

    IF overlapping_shift IS NOT NULL THEN
      RAISE EXCEPTION
        'Overlapping weekly availability shift already exists';
    END IF;
  END IF;

  NEW.updated_at := pg_catalog.now();

  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_validate_booking_availability
BEFORE INSERT OR UPDATE ON public.booking_availability
FOR EACH ROW
EXECUTE FUNCTION public.validate_booking_availability();


-- ============================================================
-- 10. BOOKING VALIDATION, SNAPSHOTS AND CONCURRENCY CONTROL
--
-- The staff/account advisory transaction lock serializes booking
-- attempts for the same staff member.
--
-- The conflict check includes:
--   - confirmed bookings
--   - pending bookings whose ten-minute hold is still active
--
-- Cancelled, completed, no-show and expired pending bookings
-- do not block a new booking.
-- ============================================================

CREATE OR REPLACE FUNCTION public.validate_mbizlipa_booking()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_settings public.booking_settings%ROWTYPE;
  v_service public.booking_services%ROWTYPE;
  v_timezone text;
  v_local_start timestamp;
  v_local_end timestamp;
  v_local_date date;
  v_local_weekday integer;
  v_buffer_end timestamp;
  v_has_weekly_window boolean := false;
  v_has_extra_window boolean := false;
  v_has_blocking_exception boolean := false;
  v_conflict_id uuid;
  v_staff_id uuid;
  v_lock_staff_ids uuid[];
  v_is_service_role boolean;
BEGIN
  -- Load tenant booking settings.
  SELECT s.*
  INTO v_settings
  FROM public.booking_settings s
  WHERE s.account_id = NEW.account_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION
      'Booking settings must be configured for this business first';
  END IF;

  v_timezone := v_settings.timezone;

  -- Only trusted server-side service-role requests may create
  -- WhatsApp or public web bookings.
  v_is_service_role := (auth.role() = 'service_role');

  IF NEW.source IN ('web', 'whatsapp')
     AND NOT v_is_service_role THEN
    RAISE EXCEPTION
      'Public and WhatsApp bookings must use the trusted server endpoint';
  END IF;

  IF NEW.source = 'web'
     AND v_settings.public_booking_enabled = false THEN
    RAISE EXCEPTION 'Public online booking is disabled';
  END IF;

  -- Manual bookings must be created by the signed-in user.
  IF NEW.source = 'manual' THEN
    IF auth.uid() IS NULL
       OR NEW.created_by_user_id IS DISTINCT FROM auth.uid()
       OR NOT public.is_account_member(NEW.account_id, 'agent') THEN
      RAISE EXCEPTION 'Not authorized to create this manual booking';
    END IF;
  END IF;

  -- Verify creator belongs to this account when supplied.
  IF NEW.created_by_user_id IS NOT NULL
     AND NOT EXISTS (
       SELECT 1
       FROM public.profiles p
       WHERE p.user_id = NEW.created_by_user_id
         AND p.account_id = NEW.account_id
     ) THEN
    RAISE EXCEPTION 'Booking creator does not belong to this account';
  END IF;

  -- Fetch active service.
  SELECT s.*
  INTO v_service
  FROM public.booking_services s
  WHERE s.id = NEW.service_id
    AND s.account_id = NEW.account_id
    AND s.is_active = true;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Selected booking service is not active';
  END IF;

  -- Verify staff is eligible for this service and account.
  IF NOT EXISTS (
    SELECT 1
    FROM public.booking_service_staff ss
    JOIN public.profiles p
      ON p.user_id = ss.staff_user_id
     AND p.account_id = ss.account_id
    WHERE ss.account_id = NEW.account_id
      AND ss.service_id = NEW.service_id
      AND ss.staff_user_id = NEW.staff_user_id
      AND ss.is_active = true
  ) THEN
    RAISE EXCEPTION
      'Selected staff member is not eligible for this service';
  END IF;

  -- New booking: copy service values into immutable snapshots.
  IF TG_OP = 'INSERT' THEN
    NEW.service_name_snapshot := v_service.name;
    NEW.price_kes_snapshot := v_service.price_kes;
    NEW.duration_minutes_snapshot := v_service.duration_minutes;
    NEW.buffer_minutes_snapshot := v_service.buffer_minutes;
    NEW.deposit_required_snapshot := v_service.deposit_required;
    NEW.deposit_amount_kes_snapshot := v_service.deposit_amount_kes;
    NEW.timezone_snapshot := v_timezone;

    NEW.ends_at :=
      NEW.starts_at
      + (v_service.duration_minutes * interval '1 minute');

    -- Auto-confirmation is not evidence of payment.
    IF v_settings.confirmation_mode = 'automatic' THEN
      NEW.status := 'confirmed';
      NEW.hold_expires_at := NULL;
    ELSE
      NEW.status := 'pending';
      NEW.hold_expires_at := pg_catalog.clock_timestamp()
        + interval '10 minutes';
    END IF;

  ELSE
    -- Tenant, source, service and customer-time snapshots cannot
    -- be rewritten by ordinary booking updates.
    IF NEW.account_id IS DISTINCT FROM OLD.account_id
       OR NEW.service_id IS DISTINCT FROM OLD.service_id
       OR NEW.source IS DISTINCT FROM OLD.source
       OR NEW.created_by_user_id IS DISTINCT FROM OLD.created_by_user_id
       OR NEW.service_name_snapshot IS DISTINCT FROM OLD.service_name_snapshot
       OR NEW.price_kes_snapshot IS DISTINCT FROM OLD.price_kes_snapshot
       OR NEW.duration_minutes_snapshot IS DISTINCT FROM OLD.duration_minutes_snapshot
       OR NEW.buffer_minutes_snapshot IS DISTINCT FROM OLD.buffer_minutes_snapshot
       OR NEW.deposit_required_snapshot IS DISTINCT FROM OLD.deposit_required_snapshot
       OR NEW.deposit_amount_kes_snapshot IS DISTINCT FROM OLD.deposit_amount_kes_snapshot
       OR NEW.timezone_snapshot IS DISTINCT FROM OLD.timezone_snapshot THEN
      RAISE EXCEPTION 'Protected booking fields cannot be changed';
    END IF;

    -- Appointment end is always derived from the stored duration.
    NEW.ends_at :=
      NEW.starts_at
      + (OLD.duration_minutes_snapshot * interval '1 minute');

    -- A pending booking receives a fresh ten-minute hold only
    -- when it is newly created. Updates do not silently extend it.
    IF NEW.status <> 'pending' THEN
      NEW.hold_expires_at := NULL;
    ELSIF OLD.status <> 'pending' THEN
      NEW.hold_expires_at := pg_catalog.clock_timestamp()
        + interval '10 minutes';
    ELSE
      NEW.hold_expires_at := OLD.hold_expires_at;
    END IF;
  END IF;

  -- Validate status transitions.
  IF TG_OP = 'UPDATE' THEN
    IF OLD.status IN ('cancelled', 'completed', 'no_show')
       AND NEW.status IS DISTINCT FROM OLD.status THEN
      RAISE EXCEPTION
        'Cancelled, completed or no-show bookings cannot be reopened';
    END IF;

    IF OLD.status = 'confirmed'
       AND NEW.status = 'pending' THEN
      RAISE EXCEPTION 'Confirmed bookings cannot return to pending';
    END IF;
  END IF;

  -- A confirmed booking must not be created in the past.
  IF NEW.starts_at <= pg_catalog.clock_timestamp() THEN
    RAISE EXCEPTION 'Booking start time must be in the future';
  END IF;

  v_local_start := NEW.starts_at AT TIME ZONE v_timezone;
  v_local_end := NEW.ends_at AT TIME ZONE v_timezone;
  v_local_date := v_local_start::date;
  v_local_weekday := EXTRACT(ISODOW FROM v_local_start)::integer - 1;

  v_buffer_end := v_local_end
    + (NEW.buffer_minutes_snapshot * interval '1 minute');

  -- Appointment plus buffer cannot cross local midnight.
  IF v_local_start::date <> v_local_end::date
     OR v_local_start::date <> v_buffer_end::date THEN
    RAISE EXCEPTION
      'Booking and its buffer must fit within the same local calendar day';
  END IF;

  -- Notice and advance booking limits apply in the account timezone.
  IF NEW.starts_at <
     pg_catalog.clock_timestamp()
       + (v_settings.minimum_notice_minutes * interval '1 minute') THEN
    RAISE EXCEPTION 'Booking does not meet the minimum notice period';
  END IF;

  IF NEW.starts_at >
     pg_catalog.clock_timestamp()
       + (v_settings.maximum_advance_days * interval '1 day') THEN
    RAISE EXCEPTION 'Booking is beyond the maximum advance period';
  END IF;

  -- At least one regular weekly shift or additional availability
  -- exception must contain the complete appointment and buffer.
  SELECT EXISTS (
    SELECT 1
    FROM public.booking_availability a
    WHERE a.account_id = NEW.account_id
      AND a.staff_user_id = NEW.staff_user_id
      AND a.day_of_week = v_local_weekday
      AND a.is_active = true
      AND v_local_start::time >= a.start_time
      AND v_buffer_end::time <= a.end_time
  )
  INTO v_has_weekly_window;

  SELECT EXISTS (
    SELECT 1
    FROM public.booking_exceptions e
    WHERE e.account_id = NEW.account_id
      AND e.staff_user_id = NEW.staff_user_id
      AND e.exception_date = v_local_date
      AND e.is_available = true
      AND (
        e.start_time IS NULL
        OR (
          v_local_start::time >= e.start_time
          AND v_buffer_end::time <= e.end_time
        )
      )
  )
  INTO v_has_extra_window;

  IF NOT v_has_weekly_window AND NOT v_has_extra_window THEN
    RAISE EXCEPTION
      'Booking does not fit within staff availability';
  END IF;

  -- Any unavailable exception overlapping the appointment or
  -- its buffer blocks the booking. NULL times mean all day.
  SELECT EXISTS (
    SELECT 1
    FROM public.booking_exceptions e
    WHERE e.account_id = NEW.account_id
      AND e.staff_user_id = NEW.staff_user_id
      AND e.exception_date = v_local_date
      AND e.is_available = false
      AND (
        e.start_time IS NULL
        OR (
          v_local_start::time < e.end_time
          AND v_buffer_end::time > e.start_time
        )
      )
  )
  INTO v_has_blocking_exception;

  IF v_has_blocking_exception THEN
    RAISE EXCEPTION
      'Staff member is unavailable during the selected time';
  END IF;

  -- Lock both old and new staff identities in stable order
  -- when staff assignment changes.
  IF TG_OP = 'UPDATE'
     AND OLD.staff_user_id IS DISTINCT FROM NEW.staff_user_id THEN
    SELECT array_agg(x.staff_id ORDER BY x.staff_id)
    INTO v_lock_staff_ids
    FROM (
      SELECT OLD.staff_user_id AS staff_id
      UNION
      SELECT NEW.staff_user_id AS staff_id
    ) x;
  ELSE
    v_lock_staff_ids := ARRAY[NEW.staff_user_id];
  END IF;

  FOREACH v_staff_id IN ARRAY v_lock_staff_ids
  LOOP
    PERFORM pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended(
        NEW.account_id::text || ':' || v_staff_id::text,
        0
      )
    );
  END LOOP;

  -- Check for overlapping appointments after acquiring the lock.
  -- Intervals are half-open: an appointment ending at 10:00
  -- does not conflict with another starting at 10:00.
  SELECT b.id
  INTO v_conflict_id
  FROM public.bookings b
  WHERE b.account_id = NEW.account_id
    AND b.staff_user_id = NEW.staff_user_id
    AND b.id IS DISTINCT FROM NEW.id
    AND (
      b.status = 'confirmed'
      OR (
        b.status = 'pending'
        AND b.hold_expires_at > pg_catalog.clock_timestamp()
      )
    )
    AND NEW.starts_at <
      (
        b.ends_at
        + (b.buffer_minutes_snapshot * interval '1 minute')
      )
    AND
      (
        NEW.ends_at
        + (NEW.buffer_minutes_snapshot * interval '1 minute')
      ) > b.starts_at
  LIMIT 1;

  IF v_conflict_id IS NOT NULL THEN
    RAISE EXCEPTION
      'Selected staff member already has a booking at this time';
  END IF;

  NEW.updated_at := pg_catalog.now();

  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_validate_mbizlipa_booking
BEFORE INSERT OR UPDATE ON public.bookings
FOR EACH ROW
EXECUTE FUNCTION public.validate_mbizlipa_booking();


-- ============================================================
-- 11. AUDIT HISTORY
-- ============================================================

CREATE OR REPLACE FUNCTION public.record_mbizlipa_booking_event()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid;
  v_old jsonb;
  v_new jsonb;
BEGIN
  v_actor := auth.uid();

  IF TG_OP = 'INSERT' THEN
    INSERT INTO public.booking_events (
      account_id,
      booking_id,
      event_type,
      old_values,
      new_values,
      actor_user_id
    )
    VALUES (
      NEW.account_id,
      NEW.id,
      'created',
      NULL,
      pg_catalog.to_jsonb(NEW),
      v_actor
    );

    RETURN NEW;
  END IF;

  v_old := pg_catalog.to_jsonb(OLD);
  v_new := pg_catalog.to_jsonb(NEW);

  IF OLD.status IS DISTINCT FROM NEW.status THEN
    INSERT INTO public.booking_events (
      account_id, booking_id, event_type,
      old_values, new_values, actor_user_id
    )
    VALUES (
      NEW.account_id,
      NEW.id,
      CASE NEW.status
        WHEN 'confirmed' THEN 'confirmed'
        WHEN 'cancelled' THEN 'cancelled'
        WHEN 'completed' THEN 'completed'
        WHEN 'no_show' THEN 'no_show'
        ELSE 'updated'
      END,
      pg_catalog.jsonb_build_object('status', OLD.status),
      pg_catalog.jsonb_build_object('status', NEW.status),
      v_actor
    );
  END IF;

  IF OLD.starts_at IS DISTINCT FROM NEW.starts_at THEN
    INSERT INTO public.booking_events (
      account_id, booking_id, event_type,
      old_values, new_values, actor_user_id
    )
    VALUES (
      NEW.account_id,
      NEW.id,
      'rescheduled',
      pg_catalog.jsonb_build_object('starts_at', OLD.starts_at),
      pg_catalog.jsonb_build_object('starts_at', NEW.starts_at),
      v_actor
    );
  END IF;

  IF OLD.staff_user_id IS DISTINCT FROM NEW.staff_user_id THEN
    INSERT INTO public.booking_events (
      account_id, booking_id, event_type,
      old_values, new_values, actor_user_id
    )
    VALUES (
      NEW.account_id,
      NEW.id,
      'staff_changed',
      pg_catalog.jsonb_build_object('staff_user_id', OLD.staff_user_id),
      pg_catalog.jsonb_build_object('staff_user_id', NEW.staff_user_id),
      v_actor
    );
  END IF;

  IF OLD.status IS NOT DISTINCT FROM NEW.status
     AND OLD.starts_at IS NOT DISTINCT FROM NEW.starts_at
     AND OLD.staff_user_id IS NOT DISTINCT FROM NEW.staff_user_id
     AND (
       OLD.customer_name IS DISTINCT FROM NEW.customer_name
       OR OLD.customer_phone IS DISTINCT FROM NEW.customer_phone
       OR OLD.customer_email IS DISTINCT FROM NEW.customer_email
       OR OLD.customer_notes IS DISTINCT FROM NEW.customer_notes
       OR OLD.internal_notes IS DISTINCT FROM NEW.internal_notes
       OR OLD.invoice_id IS DISTINCT FROM NEW.invoice_id
     ) THEN
    INSERT INTO public.booking_events (
      account_id, booking_id, event_type,
      old_values, new_values, actor_user_id
    )
    VALUES (
      NEW.account_id,
      NEW.id,
      'updated',
      v_old,
      v_new,
      v_actor
    );
  END IF;

  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_record_mbizlipa_booking_event
AFTER INSERT OR UPDATE ON public.bookings
FOR EACH ROW
EXECUTE FUNCTION public.record_mbizlipa_booking_event();


-- ============================================================
-- 12. UPDATED_AT TRIGGERS
-- ============================================================

CREATE OR REPLACE FUNCTION public.set_booking_updated_at()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  NEW.updated_at := pg_catalog.now();
  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_booking_services_updated_at
BEFORE UPDATE ON public.booking_services
FOR EACH ROW
EXECUTE FUNCTION public.set_booking_updated_at();

CREATE TRIGGER trg_booking_service_staff_updated_at
BEFORE UPDATE ON public.booking_service_staff
FOR EACH ROW
EXECUTE FUNCTION public.set_booking_updated_at();


-- ============================================================
-- 13. ROW LEVEL SECURITY
-- ============================================================

ALTER TABLE public.booking_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.booking_services ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.booking_service_staff ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.booking_availability ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.booking_exceptions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.bookings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.booking_events ENABLE ROW LEVEL SECURITY;


-- ------------------------------------------------------------
-- Booking settings
-- Members can view settings; admins and owners manage them.
-- ------------------------------------------------------------

CREATE POLICY booking_settings_select
ON public.booking_settings
FOR SELECT TO authenticated
USING (
  public.is_account_member(account_id, 'viewer')
);

CREATE POLICY booking_settings_insert
ON public.booking_settings
FOR INSERT TO authenticated
WITH CHECK (
  public.is_account_member(account_id, 'admin')
);

CREATE POLICY booking_settings_update
ON public.booking_settings
FOR UPDATE TO authenticated
USING (
  public.is_account_member(account_id, 'admin')
)
WITH CHECK (
  public.is_account_member(account_id, 'admin')
);


-- ------------------------------------------------------------
-- Services
-- ------------------------------------------------------------

CREATE POLICY booking_services_select
ON public.booking_services
FOR SELECT TO authenticated
USING (
  public.is_account_member(account_id, 'viewer')
);

CREATE POLICY booking_services_insert
ON public.booking_services
FOR INSERT TO authenticated
WITH CHECK (
  public.is_account_member(account_id, 'admin')
);

CREATE POLICY booking_services_update
ON public.booking_services
FOR UPDATE TO authenticated
USING (
  public.is_account_member(account_id, 'admin')
)
WITH CHECK (
  public.is_account_member(account_id, 'admin')
);


-- ------------------------------------------------------------
-- Service staff eligibility
-- ------------------------------------------------------------

CREATE POLICY booking_service_staff_select
ON public.booking_service_staff
FOR SELECT TO authenticated
USING (
  public.is_account_member(account_id, 'viewer')
);

CREATE POLICY booking_service_staff_insert
ON public.booking_service_staff
FOR INSERT TO authenticated
WITH CHECK (
  public.is_account_member(account_id, 'admin')
);

CREATE POLICY booking_service_staff_update
ON public.booking_service_staff
FOR UPDATE TO authenticated
USING (
  public.is_account_member(account_id, 'admin')
)
WITH CHECK (
  public.is_account_member(account_id, 'admin')
);


-- ------------------------------------------------------------
-- Weekly availability
-- Agents can manage their own shifts.
-- Admins can manage all staff shifts in their account.
-- ------------------------------------------------------------

CREATE POLICY booking_availability_select
ON public.booking_availability
FOR SELECT TO authenticated
USING (
  public.is_account_member(account_id, 'viewer')
);

CREATE POLICY booking_availability_insert
ON public.booking_availability
FOR INSERT TO authenticated
WITH CHECK (
  public.is_account_member(account_id, 'agent')
  AND (
    staff_user_id = auth.uid()
    OR public.is_account_member(account_id, 'admin')
  )
);

CREATE POLICY booking_availability_update
ON public.booking_availability
FOR UPDATE TO authenticated
USING (
  public.is_account_member(account_id, 'agent')
  AND (
    staff_user_id = auth.uid()
    OR public.is_account_member(account_id, 'admin')
  )
)
WITH CHECK (
  public.is_account_member(account_id, 'agent')
  AND (
    staff_user_id = auth.uid()
    OR public.is_account_member(account_id, 'admin')
  )
);

CREATE POLICY booking_availability_delete
ON public.booking_availability
FOR DELETE TO authenticated
USING (
  public.is_account_member(account_id, 'agent')
  AND (
    staff_user_id = auth.uid()
    OR public.is_account_member(account_id, 'admin')
  )
);


-- ------------------------------------------------------------
-- Dated exceptions
-- ------------------------------------------------------------

CREATE POLICY booking_exceptions_select
ON public.booking_exceptions
FOR SELECT TO authenticated
USING (
  public.is_account_member(account_id, 'viewer')
);

CREATE POLICY booking_exceptions_insert
ON public.booking_exceptions
FOR INSERT TO authenticated
WITH CHECK (
  public.is_account_member(account_id, 'agent')
  AND (
    staff_user_id = auth.uid()
    OR public.is_account_member(account_id, 'admin')
  )
);

CREATE POLICY booking_exceptions_update
ON public.booking_exceptions
FOR UPDATE TO authenticated
USING (
  public.is_account_member(account_id, 'agent')
  AND (
    staff_user_id = auth.uid()
    OR public.is_account_member(account_id, 'admin')
  )
)
WITH CHECK (
  public.is_account_member(account_id, 'agent')
  AND (
    staff_user_id = auth.uid()
    OR public.is_account_member(account_id, 'admin')
  )
);

CREATE POLICY booking_exceptions_delete
ON public.booking_exceptions
FOR DELETE TO authenticated
USING (
  public.is_account_member(account_id, 'agent')
  AND (
    staff_user_id = auth.uid()
    OR public.is_account_member(account_id, 'admin')
  )
);


-- ------------------------------------------------------------
-- Bookings
-- Authenticated users may create manual bookings only.
-- Public and WhatsApp bookings must use the trusted backend.
-- No direct delete policy is provided.
-- ------------------------------------------------------------

CREATE POLICY bookings_select
ON public.bookings
FOR SELECT TO authenticated
USING (
  public.is_account_member(account_id, 'viewer')
);

CREATE POLICY bookings_manual_insert
ON public.bookings
FOR INSERT TO authenticated
WITH CHECK (
  source = 'manual'
  AND created_by_user_id = auth.uid()
  AND public.is_account_member(account_id, 'agent')
);

CREATE POLICY bookings_update
ON public.bookings
FOR UPDATE TO authenticated
USING (
  public.is_account_member(account_id, 'agent')
)
WITH CHECK (
  public.is_account_member(account_id, 'agent')
);


-- ------------------------------------------------------------
-- Booking events
-- Account members can read audit history.
-- No authenticated insert, update or delete policies.
-- ------------------------------------------------------------

CREATE POLICY booking_events_select
ON public.booking_events
FOR SELECT TO authenticated
USING (
  public.is_account_member(account_id, 'viewer')
);


-- ============================================================
-- 14. TABLE PRIVILEGES
-- Review existing default privileges before applying this
-- section in the live project.
-- ============================================================

REVOKE ALL ON TABLE
  public.booking_settings,
  public.booking_services,
  public.booking_service_staff,
  public.booking_availability,
  public.booking_exceptions,
  public.bookings,
  public.booking_events
FROM PUBLIC, anon;

GRANT SELECT ON TABLE
  public.booking_settings,
  public.booking_services,
  public.booking_service_staff,
  public.booking_availability,
  public.booking_exceptions,
  public.bookings,
  public.booking_events
TO authenticated;

GRANT INSERT, UPDATE ON TABLE
  public.booking_settings,
  public.booking_services,
  public.booking_service_staff
TO authenticated;

GRANT INSERT, UPDATE, DELETE ON TABLE
  public.booking_availability,
  public.booking_exceptions
TO authenticated;

GRANT INSERT, UPDATE ON TABLE
  public.bookings
TO authenticated;

-- The service role is server-side only.
-- Never expose its key in browser code.
GRANT ALL ON TABLE
  public.booking_settings,
  public.booking_services,
  public.booking_service_staff,
  public.booking_availability,
  public.booking_exceptions,
  public.bookings,
  public.booking_events
TO service_role;


-- ============================================================
-- 15. FUNCTION EXECUTION PRIVILEGES
-- Trigger functions are not intended as client-callable RPCs.
-- ============================================================

REVOKE ALL ON FUNCTION public.validate_booking_settings()
FROM PUBLIC, anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.validate_booking_exception()
FROM PUBLIC, anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.validate_booking_availability()
FROM PUBLIC, anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.validate_mbizlipa_booking()
FROM PUBLIC, anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.record_mbizlipa_booking_event()
FROM PUBLIC, anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.set_booking_updated_at()
FROM PUBLIC, anon, authenticated, service_role;


-- ============================================================
-- 16. COMMIT
-- ============================================================

COMMIT;

-- ============================================================
-- END OF MIGRATION 049 REVIEW DRAFT
-- ============================================================
