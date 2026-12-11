-- =====================================================================
-- Campus Fan Fest — ROLES AND PRIVILEGES (Milestone_1/01_architecture.md §1.5, TB4)
--
--   fanfest_owner      NOLOGIN. Owns every object in the fanfest schema.
--   fanfest_processor  LOGIN.   EXECUTE on the two decision functions only.
--   fanfest_web        LOGIN.   SELECT on the two web views, EXECUTE on attendee_sign_in().
--
-- The decision functions are SECURITY DEFINER (run as fanfest_owner, with
-- search_path pinned in 01_schema.sql), so the app roles need no table
-- privileges at all. Neither app role can INSERT/UPDATE/DELETE anything.
--
-- Passwords are NOT set here (this file is in git). They come from .env:
--   * Init_DB.py sets them after running this file;
--   * on the first `docker compose up`, sql/05_passwords.sh sets them.
-- A LOGIN role with no password can't connect over TCP, so it is safe
-- until then.
--
-- Roles are cluster-wide, so they survive DROP SCHEMA in 01_schema.sql;
-- this file is safe to run again.
-- =====================================================================
SET search_path = fanfest, public;

DO $$
BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'fanfest_owner') THEN
        CREATE ROLE fanfest_owner NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'fanfest_processor') THEN
        CREATE ROLE fanfest_processor LOGIN;
    END IF;
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'fanfest_web') THEN
        CREATE ROLE fanfest_web LOGIN;
    END IF;
END $$;

-- ---------------------------------------------------------------------
-- Ownership: everything in the schema belongs to fanfest_owner, so the
-- SECURITY DEFINER functions don't run as a superuser.
-- (Identity sequences and indexes follow their tables.)
-- ---------------------------------------------------------------------
ALTER SCHEMA fanfest OWNER TO fanfest_owner;

DO $$
DECLARE r record;
BEGIN
    FOR r IN SELECT c.oid::regclass AS obj, c.relkind
               FROM pg_class c
              WHERE c.relnamespace = 'fanfest'::regnamespace
                AND c.relkind IN ('r', 'p', 'v', 'm')
    LOOP
        EXECUTE format('ALTER %s %s OWNER TO fanfest_owner',
                       CASE r.relkind WHEN 'v' THEN 'VIEW'
                                      WHEN 'm' THEN 'MATERIALIZED VIEW'
                                      ELSE 'TABLE' END,
                       r.obj);
    END LOOP;

    FOR r IN SELECT p.oid::regprocedure AS fn
               FROM pg_proc p
              WHERE p.pronamespace = 'fanfest'::regnamespace
    LOOP
        EXECUTE format('ALTER FUNCTION %s OWNER TO fanfest_owner', r.fn);
    END LOOP;

    FOR r IN SELECT t.oid::regtype AS typ
               FROM pg_type t
              WHERE t.typnamespace = 'fanfest'::regnamespace
                AND t.typtype = 'e'
    LOOP
        EXECUTE format('ALTER TYPE %s OWNER TO fanfest_owner', r.typ);
    END LOOP;
END $$;

-- ---------------------------------------------------------------------
-- Decision functions run with the owner's rights.
-- ---------------------------------------------------------------------
ALTER FUNCTION request_reservation(text, text, text, timestamptz, uuid) SECURITY DEFINER;
ALTER FUNCTION cancel_reservation_by_request(bigint, text, uuid)        SECURITY DEFINER;
ALTER FUNCTION attendee_sign_in(text, text)                             SECURITY DEFINER;

-- ---------------------------------------------------------------------
-- Privileges: start from nothing, then grant the minimum.
-- (PostgreSQL grants EXECUTE on new functions to PUBLIC by default.)
-- ---------------------------------------------------------------------
REVOKE ALL ON SCHEMA fanfest FROM PUBLIC;
REVOKE ALL ON ALL TABLES    IN SCHEMA fanfest FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA fanfest FROM PUBLIC;

GRANT USAGE ON SCHEMA fanfest TO fanfest_web, fanfest_processor;

-- web: list events, show request status, and check a sign-in, nothing else
-- (it never sees password hashes: attendee_sign_in() only answers OK/INVALID/...)
GRANT SELECT ON v_event_availability, v_web_request TO fanfest_web;
GRANT EXECUTE ON FUNCTION attendee_sign_in(text, text) TO fanfest_web;

-- processor: decide requests and cancels, nothing else
GRANT EXECUTE ON FUNCTION
    request_reservation(text, text, text, timestamptz, uuid),
    cancel_reservation_by_request(bigint, text, uuid)
TO fanfest_processor;

-- Every web/processor session starts in the fanfest schema.
ALTER ROLE fanfest_web       SET search_path = fanfest;
ALTER ROLE fanfest_processor SET search_path = fanfest;
