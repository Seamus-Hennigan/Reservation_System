-- =====================================================================
-- Campus Fan Fest Reservation Database — SCHEMA
-- PostgreSQL 13+ (tested on 16)
--
-- All events, people and identifiers in this database are FICTIONAL
-- instructional data. Event names are used as plain text only; they do
-- not represent real games, official team/WWE events, or appearances.
-- =====================================================================

DROP SCHEMA IF EXISTS fanfest CASCADE;
CREATE SCHEMA fanfest;
SET search_path = fanfest, public;

-- bcrypt password hashing for attendee sign-in (crypt(), gen_salt()).
-- Lives in public, so it survives the DROP SCHEMA above.
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA public;

-- ---------------------------------------------------------------------
-- Enumerated types
-- ---------------------------------------------------------------------
CREATE TYPE request_outcome AS ENUM (
    'ACCEPTED',                       -- seat reserved
    'REJECTED_CAPACITY',              -- event already full
    'REJECTED_DUPLICATE',             -- attendee already holds a seat for this event
    'REJECTED_REGISTRATION_CLOSED',   -- event not accepting requests
    'REJECTED_ATTENDEE_INACTIVE'      -- attendee account is inactive
);

CREATE TYPE dataset_kind AS ENUM (
    'REQUIRED_DEMO',     -- the three required demonstration events
    'ADDITIONAL_DEMO',   -- extra demo rows we chose to add
    'TEST_FIXTURE'       -- small, clearly labeled rows for concurrency tests
);

-- ---------------------------------------------------------------------
-- campus_location
-- ---------------------------------------------------------------------
CREATE TABLE campus_location (
    location_id    smallint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    location_name  text NOT NULL UNIQUE CHECK (btrim(location_name) <> '')
);

-- ---------------------------------------------------------------------
-- event
--   reserved_count is maintained ONLY by triggers on reservation.
--   The CHECK constraint makes overbooking impossible even if the
--   application logic is bypassed.
-- ---------------------------------------------------------------------
CREATE TABLE event (
    event_id           integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    event_code         text NOT NULL UNIQUE CHECK (event_code ~ '^[A-Z0-9-]{3,20}$'),
    event_name         text NOT NULL CHECK (btrim(event_name) <> ''),
    location_id        smallint NOT NULL REFERENCES campus_location
                           ON UPDATE CASCADE ON DELETE RESTRICT,
    capacity           integer NOT NULL CHECK (capacity > 0),
    reserved_count     integer NOT NULL DEFAULT 0,
    starts_at          timestamptz NOT NULL,
    registration_open  boolean NOT NULL DEFAULT true,
    dataset_kind       dataset_kind NOT NULL DEFAULT 'ADDITIONAL_DEMO',
    is_fictional       boolean NOT NULL DEFAULT true,
    created_at         timestamptz NOT NULL DEFAULT now(),

    CONSTRAINT event_reserved_within_capacity
        CHECK (reserved_count BETWEEN 0 AND capacity),
    CONSTRAINT event_must_be_fictional
        CHECK (is_fictional),
    CONSTRAINT event_test_fixture_labeled
        CHECK (dataset_kind <> 'TEST_FIXTURE'
               OR (event_name LIKE '[TEST FIXTURE]%' AND event_code LIKE 'TST-%')),
    CONSTRAINT event_name_location_start_uq
        UNIQUE (event_name, location_id, starts_at)
);

COMMENT ON TABLE event IS
  'Fictional instructional events. Names are plain text; not real or official events.';

-- ---------------------------------------------------------------------
-- attendee  (invented people only; emails use reserved example domain)
-- ---------------------------------------------------------------------
CREATE TABLE attendee (
    attendee_id      integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    attendee_code    text NOT NULL UNIQUE CHECK (attendee_code ~ '^(FAN|TST)-[0-9]{4}$'),
    first_name       text NOT NULL CHECK (btrim(first_name) <> ''),
    last_name        text NOT NULL CHECK (btrim(last_name) <> ''),
    email            text NOT NULL CHECK (email ~* '^[a-z0-9._-]+@fanfest\.example$'),
    is_active        boolean NOT NULL DEFAULT true,
    is_test_fixture  boolean NOT NULL DEFAULT false,
    created_at       timestamptz NOT NULL DEFAULT now(),

    CONSTRAINT attendee_fixture_labeled
        CHECK (is_test_fixture = (attendee_code LIKE 'TST-%'))
);
CREATE UNIQUE INDEX attendee_email_ci_uq ON attendee (lower(email));

-- ---------------------------------------------------------------------
-- attendee_login — sign-in credentials, one row per attendee who can sign in
--   password_hash is bcrypt (pgcrypto). Hashes never leave the database:
--   the web role can only call attendee_sign_in(), which returns yes/no.
--   After 5 wrong passwords in a row the account is locked for 15 minutes.
-- ---------------------------------------------------------------------
CREATE TABLE attendee_login (
    attendee_id      integer PRIMARY KEY REFERENCES attendee ON DELETE RESTRICT,
    password_hash    text NOT NULL CHECK (password_hash LIKE '$2a$%'),
    failed_attempts  integer NOT NULL DEFAULT 0 CHECK (failed_attempts >= 0),
    locked_until     timestamptz,
    password_set_at  timestamptz NOT NULL DEFAULT clock_timestamp(),
    last_sign_in_at  timestamptz
);

-- ---------------------------------------------------------------------
-- reservation_request — immutable log of EVERY request and its outcome
-- ---------------------------------------------------------------------
CREATE TABLE reservation_request (
    request_id      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    event_id        integer NOT NULL REFERENCES event ON DELETE RESTRICT,
    attendee_id     integer NOT NULL REFERENCES attendee ON DELETE RESTRICT,
    requested_at    timestamptz NOT NULL DEFAULT clock_timestamp(),
    channel         text NOT NULL DEFAULT 'web'
                        CHECK (channel IN ('web', 'mobile', 'kiosk', 'load_test')),
    outcome         request_outcome NOT NULL,
    outcome_detail  text,
    -- idempotency key sent by the web form: resubmitting the same form
    -- returns the original request instead of logging a new one
    request_key     uuid CONSTRAINT reservation_request_key_uq UNIQUE,

    -- target for the composite FK from reservation (see below)
    CONSTRAINT reservation_request_link_uq
        UNIQUE (request_id, event_id, attendee_id, outcome)
);
CREATE INDEX reservation_request_event_outcome_ix ON reservation_request (event_id, outcome);
CREATE INDEX reservation_request_attendee_ix      ON reservation_request (attendee_id);

-- ---------------------------------------------------------------------
-- reservation — one row per held seat
--   * UNIQUE(event_id, attendee_id) blocks duplicate seats
--   * composite FK guarantees each seat came from an ACCEPTED request
--     for the same event and attendee
-- ---------------------------------------------------------------------
CREATE TABLE reservation (
    reservation_id  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    event_id        integer NOT NULL REFERENCES event ON DELETE RESTRICT,
    attendee_id     integer NOT NULL REFERENCES attendee ON DELETE RESTRICT,
    request_id      bigint  NOT NULL UNIQUE,
    request_outcome request_outcome NOT NULL DEFAULT 'ACCEPTED'
                        CHECK (request_outcome = 'ACCEPTED'),
    reserved_at     timestamptz NOT NULL DEFAULT clock_timestamp(),

    CONSTRAINT reservation_one_per_attendee_event UNIQUE (event_id, attendee_id),
    CONSTRAINT reservation_from_accepted_request
        FOREIGN KEY (request_id, event_id, attendee_id, request_outcome)
        REFERENCES reservation_request (request_id, event_id, attendee_id, outcome)
        ON DELETE RESTRICT
);
CREATE INDEX reservation_attendee_ix ON reservation (attendee_id);

-- ---------------------------------------------------------------------
-- reservation_cancellation — append-only log of seats given back
--   * request_id UNIQUE: an accepted request's seat is released at most once
--   * request_key UNIQUE: the same cancel message is never applied twice
--   Written only by cancel_reservation_by_request().
-- ---------------------------------------------------------------------
CREATE TABLE reservation_cancellation (
    cancellation_id  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    request_id       bigint NOT NULL UNIQUE REFERENCES reservation_request ON DELETE RESTRICT,
    request_key      uuid UNIQUE,
    cancelled_at     timestamptz NOT NULL DEFAULT clock_timestamp()
);

-- ---------------------------------------------------------------------
-- Triggers: keep event.reserved_count in sync and protect it
-- ---------------------------------------------------------------------
CREATE FUNCTION trg_reservation_count() RETURNS trigger
LANGUAGE plpgsql SET search_path = fanfest, pg_temp AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        -- Row lock on event serializes concurrent inserts; the CHECK
        -- constraint rejects the insert if it would exceed capacity.
        UPDATE event SET reserved_count = reserved_count + 1
         WHERE event_id = NEW.event_id;
        RETURN NEW;
    ELSIF TG_OP = 'DELETE' THEN
        UPDATE event SET reserved_count = reserved_count - 1
         WHERE event_id = OLD.event_id;
        RETURN OLD;
    END IF;
    RETURN NULL;
END $$;

CREATE TRIGGER reservation_count_aiud
AFTER INSERT OR DELETE ON reservation
FOR EACH ROW EXECUTE FUNCTION trg_reservation_count();

CREATE FUNCTION trg_reservation_no_move() RETURNS trigger
LANGUAGE plpgsql SET search_path = fanfest, pg_temp AS $$
BEGIN
    RAISE EXCEPTION 'Reservations cannot be moved between events/attendees; cancel and re-request instead'
        USING ERRCODE = 'integrity_constraint_violation';
END $$;

CREATE TRIGGER reservation_no_move_bu
BEFORE UPDATE OF event_id, attendee_id ON reservation
FOR EACH ROW EXECUTE FUNCTION trg_reservation_no_move();

CREATE FUNCTION trg_event_protect_count() RETURNS trigger
LANGUAGE plpgsql SET search_path = fanfest, pg_temp AS $$
BEGIN
    -- Only the reservation trigger (nested depth >= 2) may change the count.
    IF NEW.reserved_count IS DISTINCT FROM OLD.reserved_count
       AND pg_trigger_depth() < 2 THEN
        RAISE EXCEPTION 'event.reserved_count is derived and cannot be edited directly'
            USING ERRCODE = 'integrity_constraint_violation';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER event_protect_count_bu
BEFORE UPDATE OF reserved_count ON event
FOR EACH ROW EXECUTE FUNCTION trg_event_protect_count();

CREATE FUNCTION trg_request_immutable() RETURNS trigger
LANGUAGE plpgsql SET search_path = fanfest, pg_temp AS $$
BEGIN
    RAISE EXCEPTION '% rows are an audit log and cannot be updated', TG_TABLE_NAME
        USING ERRCODE = 'integrity_constraint_violation';
END $$;

CREATE TRIGGER reservation_request_immutable_bu
BEFORE UPDATE ON reservation_request
FOR EACH ROW EXECUTE FUNCTION trg_request_immutable();

CREATE TRIGGER reservation_cancellation_immutable_bu
BEFORE UPDATE ON reservation_cancellation
FOR EACH ROW EXECUTE FUNCTION trg_request_immutable();

-- ---------------------------------------------------------------------
-- request_reservation(): the ONLY supported way to request a seat.
--   Locks the event row (SELECT ... FOR UPDATE) so concurrent requests
--   for the same event are evaluated one at a time, logs every request,
--   and creates a reservation only when the request is accepted.
--   sql/04_roles.sql makes it SECURITY DEFINER and grants it to the
--   processor role only.
-- ---------------------------------------------------------------------
CREATE FUNCTION request_reservation(
    p_attendee_code text,
    p_event_code    text,
    p_channel       text        DEFAULT 'web',
    p_requested_at  timestamptz DEFAULT NULL,
    p_request_key   uuid        DEFAULT NULL
) RETURNS TABLE (request_id bigint, outcome request_outcome, outcome_detail text)
LANGUAGE plpgsql SET search_path = fanfest, pg_temp AS $$
DECLARE
    v_att   attendee%ROWTYPE;
    v_evt   event%ROWTYPE;
    v_out   request_outcome;
    v_det   text;
    v_req   bigint;
    v_when  timestamptz := COALESCE(p_requested_at, clock_timestamp());
BEGIN
    SELECT * INTO v_att FROM attendee a WHERE a.attendee_code = p_attendee_code;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Unknown attendee code %', p_attendee_code
            USING ERRCODE = 'no_data_found';
    END IF;

    -- Lock the event row: serializes all requests for this event.
    SELECT * INTO v_evt FROM event e WHERE e.event_code = p_event_code FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Unknown event code %', p_event_code
            USING ERRCODE = 'no_data_found';
    END IF;

    -- Same idempotency key seen before: return that request, log nothing.
    -- Checked after the event lock so two identical submits can't both pass.
    IF p_request_key IS NOT NULL THEN
        RETURN QUERY
            SELECT rr.request_id, rr.outcome, rr.outcome_detail
              FROM reservation_request rr
             WHERE rr.request_key = p_request_key;
        IF FOUND THEN
            RETURN;
        END IF;
    END IF;

    IF EXISTS (SELECT 1 FROM reservation r
                WHERE r.event_id = v_evt.event_id AND r.attendee_id = v_att.attendee_id) THEN
        v_out := 'REJECTED_DUPLICATE';
        v_det := 'Attendee already holds a reservation for this event';
    ELSIF NOT v_evt.registration_open THEN
        v_out := 'REJECTED_REGISTRATION_CLOSED';
        v_det := 'Registration for this event is closed';
    ELSIF NOT v_att.is_active THEN
        v_out := 'REJECTED_ATTENDEE_INACTIVE';
        v_det := 'Attendee account is inactive';
    ELSIF v_evt.reserved_count >= v_evt.capacity THEN
        v_out := 'REJECTED_CAPACITY';
        v_det := format('Event full (%s/%s)', v_evt.reserved_count, v_evt.capacity);
    ELSE
        v_out := 'ACCEPTED';
        v_det := format('Seat %s of %s', v_evt.reserved_count + 1, v_evt.capacity);
    END IF;

    INSERT INTO reservation_request (event_id, attendee_id, requested_at, channel, outcome, outcome_detail, request_key)
    VALUES (v_evt.event_id, v_att.attendee_id, v_when, p_channel, v_out, v_det, p_request_key)
    RETURNING reservation_request.request_id INTO v_req;

    IF v_out = 'ACCEPTED' THEN
        INSERT INTO reservation (event_id, attendee_id, request_id, reserved_at)
        VALUES (v_evt.event_id, v_att.attendee_id, v_req, v_when);
    END IF;

    RETURN QUERY SELECT v_req, v_out, v_det;
END $$;

-- ---------------------------------------------------------------------
-- cancel_reservation_by_request(): the supported way to cancel a seat.
--   Cancels by the ACCEPTED request that created the seat, never by
--   attendee + event, so a late or repeated cancel can't release a seat
--   the attendee booked again afterwards. Locks the event row like
--   request_reservation(). Returns a row for every decision:
--     CANCELLED              seat released now (or this same cancel key
--                            was already applied: same answer again)
--     ALREADY_CANCELLED      that request's seat was released earlier
--     REJECTED_NOT_OWNER     request belongs to another attendee
--     REJECTED_NOT_ACCEPTED  request was rejected, so it never held a seat
--   Unknown request id or attendee code raises no_data_found (P0002).
-- ---------------------------------------------------------------------
CREATE FUNCTION cancel_reservation_by_request(
    p_request_id    bigint,
    p_attendee_code text,
    p_request_key   uuid DEFAULT NULL
) RETURNS TABLE (request_id bigint, outcome text, outcome_detail text)
LANGUAGE plpgsql SET search_path = fanfest, pg_temp AS $$
DECLARE
    v_req   reservation_request%ROWTYPE;
    v_att   attendee%ROWTYPE;
    v_code  text;
BEGIN
    SELECT * INTO v_req FROM reservation_request rr WHERE rr.request_id = p_request_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Unknown request %', p_request_id
            USING ERRCODE = 'no_data_found';
    END IF;

    SELECT * INTO v_att FROM attendee a WHERE a.attendee_code = p_attendee_code;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Unknown attendee code %', p_attendee_code
            USING ERRCODE = 'no_data_found';
    END IF;

    -- Same lock as request_reservation(): one decision per event at a time.
    SELECT e.event_code INTO v_code FROM event e WHERE e.event_id = v_req.event_id FOR UPDATE;

    -- This cancel message was already applied: give the same answer again.
    IF p_request_key IS NOT NULL THEN
        RETURN QUERY
            SELECT c.request_id, 'CANCELLED'::text, 'Already applied for this request_key'::text
              FROM reservation_cancellation c
             WHERE c.request_key = p_request_key;
        IF FOUND THEN
            RETURN;
        END IF;
    END IF;

    IF v_req.attendee_id <> v_att.attendee_id THEN
        RETURN QUERY SELECT p_request_id, 'REJECTED_NOT_OWNER'::text,
                            'Request belongs to another attendee'::text;
    ELSIF v_req.outcome <> 'ACCEPTED' THEN
        RETURN QUERY SELECT p_request_id, 'REJECTED_NOT_ACCEPTED'::text,
                            'Request was not accepted, so it holds no seat'::text;
    ELSIF NOT EXISTS (SELECT 1 FROM reservation r WHERE r.request_id = p_request_id) THEN
        RETURN QUERY SELECT p_request_id, 'ALREADY_CANCELLED'::text,
                            'Seat was already released'::text;
    ELSE
        DELETE FROM reservation r WHERE r.request_id = p_request_id;
        INSERT INTO reservation_cancellation (request_id, request_key)
        VALUES (p_request_id, p_request_key);
        RETURN QUERY SELECT p_request_id, 'CANCELLED'::text,
                            format('Seat released for %s', v_code);
    END IF;
END $$;

-- Operator tool: cancel by attendee + event (frees capacity via the delete
-- trigger). Not granted to the app roles; apps use cancel_reservation_by_request().
CREATE FUNCTION cancel_reservation(p_attendee_code text, p_event_code text)
RETURNS boolean
LANGUAGE plpgsql SET search_path = fanfest, pg_temp AS $$
DECLARE v_rows int;
BEGIN
    PERFORM 1 FROM event WHERE event_code = p_event_code FOR UPDATE;
    DELETE FROM reservation r
     USING event e, attendee a
     WHERE r.event_id = e.event_id AND r.attendee_id = a.attendee_id
       AND e.event_code = p_event_code AND a.attendee_code = p_attendee_code;
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    RETURN v_rows = 1;
END $$;

-- ---------------------------------------------------------------------
-- Sign-in
-- ---------------------------------------------------------------------

-- set_attendee_password(): operator tool (Init_DB.py, sql/05_passwords.sh).
-- Not granted to the app roles.
CREATE FUNCTION set_attendee_password(p_attendee_code text, p_password text)
RETURNS void
LANGUAGE plpgsql SET search_path = fanfest, pg_temp AS $$
DECLARE v_id integer;
BEGIN
    IF p_password IS NULL OR length(p_password) < 8 THEN
        RAISE EXCEPTION 'Password must be at least 8 characters'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    SELECT a.attendee_id INTO v_id FROM attendee a WHERE a.attendee_code = p_attendee_code;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Unknown attendee code %', p_attendee_code
            USING ERRCODE = 'no_data_found';
    END IF;
    INSERT INTO attendee_login (attendee_id, password_hash)
    VALUES (v_id, public.crypt(p_password, public.gen_salt('bf', 10)))
    ON CONFLICT (attendee_id) DO UPDATE
       SET password_hash   = EXCLUDED.password_hash,
           failed_attempts = 0,
           locked_until    = NULL,
           password_set_at = clock_timestamp();
END $$;

-- ---------------------------------------------------------------------
-- attendee_sign_in(): the web's only way to check a password.
--   p_login is an email (any case) or an attendee code. Returns one row:
--     OK        password correct; attendee_code and name filled in
--     INVALID   unknown login, no password set, or wrong password
--     LOCKED    5 wrong passwords in a row; try again after 15 minutes
--     INACTIVE  password correct, but the attendee account is inactive
--   An unknown login still runs one bcrypt hash, so response time doesn't
--   reveal which logins exist.
--   sql/04_roles.sql makes it SECURITY DEFINER and grants it to fanfest_web.
-- ---------------------------------------------------------------------
CREATE FUNCTION attendee_sign_in(p_login text, p_password text)
RETURNS TABLE (outcome text, attendee_code text, first_name text, last_name text)
LANGUAGE plpgsql SET search_path = fanfest, pg_temp AS $$
DECLARE
    c_max_failures constant integer  := 5;
    c_lock_for     constant interval := '15 minutes';
    v_att     attendee%ROWTYPE;
    v_hash    text;
    v_locked  timestamptz;
BEGIN
    SELECT a.* INTO v_att
      FROM attendee a
     WHERE a.attendee_code = upper(btrim(p_login))
        OR lower(a.email)  = lower(btrim(p_login));
    IF FOUND THEN
        -- Row lock: concurrent attempts for one account are counted one at a time.
        SELECT l.password_hash, l.locked_until INTO v_hash, v_locked
          FROM attendee_login l
         WHERE l.attendee_id = v_att.attendee_id
           FOR UPDATE;
    END IF;

    IF v_hash IS NULL THEN
        PERFORM public.crypt(coalesce(p_password, ''), public.gen_salt('bf', 10));
        RETURN QUERY SELECT 'INVALID'::text, NULL::text, NULL::text, NULL::text;
        RETURN;
    END IF;

    IF v_locked > clock_timestamp() THEN
        RETURN QUERY SELECT 'LOCKED'::text, NULL::text, NULL::text, NULL::text;
        RETURN;
    END IF;

    IF v_hash IS DISTINCT FROM public.crypt(coalesce(p_password, ''), v_hash) THEN
        UPDATE attendee_login l
           SET failed_attempts = CASE WHEN l.failed_attempts + 1 >= c_max_failures
                                      THEN 0 ELSE l.failed_attempts + 1 END,
               locked_until    = CASE WHEN l.failed_attempts + 1 >= c_max_failures
                                      THEN clock_timestamp() + c_lock_for END
         WHERE l.attendee_id = v_att.attendee_id;
        RETURN QUERY SELECT 'INVALID'::text, NULL::text, NULL::text, NULL::text;
    ELSIF NOT v_att.is_active THEN
        RETURN QUERY SELECT 'INACTIVE'::text, NULL::text, NULL::text, NULL::text;
    ELSE
        UPDATE attendee_login l
           SET failed_attempts = 0, locked_until = NULL, last_sign_in_at = clock_timestamp()
         WHERE l.attendee_id = v_att.attendee_id;
        RETURN QUERY SELECT 'OK'::text, v_att.attendee_code, v_att.first_name, v_att.last_name;
    END IF;
END $$;

-- ---------------------------------------------------------------------
-- Reporting views
-- ---------------------------------------------------------------------
CREATE VIEW v_event_availability AS
SELECT e.event_id,
       e.event_code,
       e.event_name,
       l.location_name                          AS campus_location,
       e.capacity,
       e.reserved_count,
       e.capacity - e.reserved_count            AS seats_left,
       CASE WHEN NOT e.registration_open           THEN 'CLOSED'
            WHEN e.reserved_count >= e.capacity    THEN 'FULL'
            ELSE 'OPEN' END                     AS status,
       e.dataset_kind,
       e.starts_at
FROM event e
JOIN campus_location l USING (location_id);

CREATE VIEW v_request_outcomes AS
SELECT e.event_code,
       e.event_name,
       count(*)                                                        AS total_requests,
       count(*) FILTER (WHERE rr.outcome = 'ACCEPTED')                 AS accepted,
       count(*) FILTER (WHERE rr.outcome = 'REJECTED_CAPACITY')        AS rejected_capacity,
       count(*) FILTER (WHERE rr.outcome = 'REJECTED_DUPLICATE')       AS rejected_duplicate,
       count(*) FILTER (WHERE rr.outcome = 'REJECTED_REGISTRATION_CLOSED') AS rejected_closed,
       count(*) FILTER (WHERE rr.outcome = 'REJECTED_ATTENDEE_INACTIVE')   AS rejected_inactive
FROM reservation_request rr
JOIN event e USING (event_id)
GROUP BY e.event_code, e.event_name;

-- One row per request in the shape the website uses (src/includes/data.php).
--   status: confirmed | rejected | cancelled
--   An ACCEPTED request whose seat was later released is 'cancelled'.
--   request_key lets the status page find a request it first saw in Redis.
CREATE VIEW v_web_request AS
SELECT rr.request_id,
       rr.request_key,
       a.attendee_code,
       e.event_id,
       e.event_code,
       e.event_name,
       l.location_name                                AS campus,
       CASE WHEN rr.outcome <> 'ACCEPTED' THEN 'rejected'
            WHEN r.reservation_id IS NULL  THEN 'cancelled'
            ELSE 'confirmed' END                      AS status,
       CASE WHEN rr.outcome <> 'ACCEPTED' THEN rr.outcome_detail END AS reason,
       rr.requested_at
FROM reservation_request rr
JOIN attendee a        USING (attendee_id)
JOIN event e           USING (event_id)
JOIN campus_location l ON l.location_id = e.location_id
LEFT JOIN reservation r ON r.request_id = rr.request_id;

CREATE VIEW v_request_log AS
SELECT rr.request_id, rr.requested_at, a.attendee_code,
       a.first_name || ' ' || a.last_name AS attendee_name,
       e.event_code, e.event_name, rr.channel, rr.outcome, rr.outcome_detail
FROM reservation_request rr
JOIN attendee a USING (attendee_id)
JOIN event    e USING (event_id);
