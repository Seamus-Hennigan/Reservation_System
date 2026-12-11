-- =====================================================================
-- Campus Fan Fest — VERIFICATION
-- Proves the rules in Milestone_1/02_data_model.md §2.5 hold.
--
-- Run right after Init_DB.py (section 1 checks the untouched seed data):
--   docker exec -i reservation_db sh -c \
--     'psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"' < sql/tests/verify.sql
--
-- Every check prints "PASS ..."; the first failure stops the script.
-- Everything runs in one transaction that is ROLLED BACK at the end, so
-- running this never changes the data.
-- =====================================================================
\set ON_ERROR_STOP on
BEGIN;
SET search_path = fanfest, public;

-- Shared invariants, checked after the seed data and again at the end.
CREATE FUNCTION pg_temp.check_invariants(p_label text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    ASSERT NOT EXISTS (
        SELECT 1 FROM fanfest.event e
         WHERE e.reserved_count <> (SELECT count(*) FROM fanfest.reservation r WHERE r.event_id = e.event_id)
    ), p_label || ': event.reserved_count differs from the number of reservation rows';

    ASSERT NOT EXISTS (
        SELECT 1 FROM fanfest.event e WHERE e.reserved_count > e.capacity
    ), p_label || ': an event is over capacity';

    ASSERT NOT EXISTS (
        SELECT 1 FROM fanfest.reservation_request rr
         WHERE rr.outcome = 'ACCEPTED'
           AND NOT EXISTS (SELECT 1 FROM fanfest.reservation r WHERE r.request_id = rr.request_id)
           AND NOT EXISTS (SELECT 1 FROM fanfest.reservation_cancellation c WHERE c.request_id = rr.request_id)
    ), p_label || ': an accepted request has neither a seat nor a cancellation';

    ASSERT NOT EXISTS (
        SELECT 1 FROM fanfest.reservation_cancellation c
          JOIN fanfest.reservation r ON r.request_id = c.request_id
    ), p_label || ': a cancelled request still holds its seat';

    RAISE NOTICE 'PASS %: seat counts match rows; every accepted request holds its seat or was cancelled', p_label;
END $$;

-- Request id of <attendee>'s request for <event> with <outcome>.
CREATE FUNCTION pg_temp.req(p_attendee text, p_event text, p_outcome fanfest.request_outcome) RETURNS bigint
LANGUAGE sql AS $$
    SELECT max(rr.request_id)
      FROM fanfest.reservation_request rr
      JOIN fanfest.attendee a USING (attendee_id)
      JOIN fanfest.event e    USING (event_id)
     WHERE a.attendee_code = p_attendee AND e.event_code = p_event AND rr.outcome = p_outcome
$$;

-- ---------------------------------------------------------------------
-- 1. Seed data matches the scenario map in 03_seed_reservation_requests.sql
-- ---------------------------------------------------------------------
DO $$
DECLARE r record;
BEGIN
    FOR r IN SELECT * FROM (VALUES
            ('FF-WWE-HIST', 19, 16, 2, 1, 0, 0),
            ('FF-49ERS-WP', 25, 22, 0, 2, 0, 1),
            ('FF-HEAT-WP',  16, 14, 0, 1, 0, 1),
            ('FF-TRIVIA',    2,  0, 0, 0, 2, 0)
        ) AS x(code, total, accepted, capacity, duplicate, closed, inactive)
    LOOP
        ASSERT (SELECT (o.total_requests, o.accepted, o.rejected_capacity, o.rejected_duplicate,
                        o.rejected_closed, o.rejected_inactive)
                     = (r.total, r.accepted, r.capacity, r.duplicate, r.closed, r.inactive)
                  FROM v_request_outcomes o WHERE o.event_code = r.code),
               format('1: outcomes for %s differ from the scenario map (was the app used since Init_DB.py?)', r.code);
    END LOOP;
    ASSERT (SELECT status FROM v_event_availability WHERE event_code = 'FF-WWE-HIST') = 'FULL',
           '1: WWE History Night should be FULL';
    RAISE NOTICE 'PASS 1: seed outcomes match the scenario map (WWE 16/16 FULL, 2 over capacity, 4 duplicates, 2 inactive, 2 closed)';
END $$;

-- ---------------------------------------------------------------------
-- 2. Derived counts
-- ---------------------------------------------------------------------
DO $$ BEGIN PERFORM pg_temp.check_invariants('2'); END $$;

-- ---------------------------------------------------------------------
-- 3. Table-level rules hold even when the functions are bypassed.
--    Each test runs in its own sub-block, so its changes roll back.
-- ---------------------------------------------------------------------
DO $$
DECLARE
    v_evt int;
    v_att int;
    v_req bigint;
BEGIN
    -- (a) No overbooking: a seat inserted directly into a full event
    BEGIN
        SELECT event_id    INTO v_evt FROM event    WHERE event_code    = 'FF-WWE-HIST';
        SELECT attendee_id INTO v_att FROM attendee WHERE attendee_code = 'FAN-0017';
        INSERT INTO reservation_request (event_id, attendee_id, outcome)
        VALUES (v_evt, v_att, 'ACCEPTED') RETURNING request_id INTO v_req;
        INSERT INTO reservation (event_id, attendee_id, request_id) VALUES (v_evt, v_att, v_req);
        RAISE EXCEPTION 'FAIL (a): a seat was inserted into a full event';
    EXCEPTION WHEN check_violation THEN
        RAISE NOTICE 'PASS (a): direct insert into a full event -> check_violation';
    END;

    -- (b) One seat per attendee per event: FAN-0001 already holds a 49ers seat
    BEGIN
        SELECT event_id    INTO v_evt FROM event    WHERE event_code    = 'FF-49ERS-WP';
        SELECT attendee_id INTO v_att FROM attendee WHERE attendee_code = 'FAN-0001';
        INSERT INTO reservation_request (event_id, attendee_id, outcome)
        VALUES (v_evt, v_att, 'ACCEPTED') RETURNING request_id INTO v_req;
        INSERT INTO reservation (event_id, attendee_id, request_id) VALUES (v_evt, v_att, v_req);
        RAISE EXCEPTION 'FAIL (b): a second seat was inserted for the same attendee and event';
    EXCEPTION WHEN unique_violation THEN
        RAISE NOTICE 'PASS (b): second seat for the same attendee and event -> unique_violation';
    END;

    -- (c) A seat only comes from an accepted request: FAN-0024's request was rejected (inactive)
    BEGIN
        SELECT event_id    INTO v_evt FROM event    WHERE event_code    = 'FF-49ERS-WP';
        SELECT attendee_id INTO v_att FROM attendee WHERE attendee_code = 'FAN-0024';
        v_req := pg_temp.req('FAN-0024', 'FF-49ERS-WP', 'REJECTED_ATTENDEE_INACTIVE');
        INSERT INTO reservation (event_id, attendee_id, request_id) VALUES (v_evt, v_att, v_req);
        RAISE EXCEPTION 'FAIL (c): a seat was created from a rejected request';
    EXCEPTION WHEN foreign_key_violation THEN
        RAISE NOTICE 'PASS (c): seat from a rejected request -> foreign_key_violation';
    END;

    -- (d) Seat counts can't be edited by hand
    BEGIN
        UPDATE event SET reserved_count = 0 WHERE event_code = 'FF-HEAT-WP';
        RAISE EXCEPTION 'FAIL (d): reserved_count was edited directly';
    EXCEPTION WHEN integrity_constraint_violation THEN
        RAISE NOTICE 'PASS (d): editing event.reserved_count -> integrity_constraint_violation';
    END;

    -- (f) The request log can't be rewritten
    BEGIN
        UPDATE reservation_request SET outcome_detail = 'edited'
         WHERE request_id = (SELECT min(request_id) FROM reservation_request);
        RAISE EXCEPTION 'FAIL (f): a reservation_request row was updated';
    EXCEPTION WHEN integrity_constraint_violation THEN
        RAISE NOTICE 'PASS (f): updating reservation_request -> integrity_constraint_violation';
    END;

    -- (g) Seats can't be moved to another attendee
    BEGIN
        UPDATE reservation SET attendee_id = (SELECT attendee_id FROM attendee WHERE attendee_code = 'FAN-0024')
         WHERE reservation_id = (SELECT min(reservation_id) FROM reservation);
        RAISE EXCEPTION 'FAIL (g): a seat was moved to another attendee';
    EXCEPTION WHEN integrity_constraint_violation THEN
        RAISE NOTICE 'PASS (g): moving a seat -> integrity_constraint_violation';
    END;
END $$;

-- ---------------------------------------------------------------------
-- 4. Cancellation: (e) frees the seat, and cancel_reservation_by_request()
--    releases exactly the seat of the request it names.
-- ---------------------------------------------------------------------
DO $$
DECLARE
    r       record;
    v_req   bigint;
    v_old   bigint;
    v_new   bigint;
    k_first uuid := gen_random_uuid();
BEGIN
    -- (e) Cancel FAN-0016's WWE seat; WWE goes 16 -> 15, and FAN-0017 now gets in
    v_req := pg_temp.req('FAN-0016', 'FF-WWE-HIST', 'ACCEPTED');
    SELECT * INTO r FROM cancel_reservation_by_request(v_req, 'FAN-0016', k_first);
    ASSERT r.outcome = 'CANCELLED', '(e): cancel returned ' || r.outcome;
    ASSERT (SELECT reserved_count FROM event WHERE event_code = 'FF-WWE-HIST') = 15, '(e): WWE count is not 15';
    ASSERT (SELECT status FROM v_web_request WHERE request_id = v_req) = 'cancelled', '(e): status is not cancelled';
    SELECT * INTO r FROM request_reservation('FAN-0017', 'FF-WWE-HIST');
    ASSERT r.outcome = 'ACCEPTED', '(e): FAN-0017 was not accepted after the cancel: ' || r.outcome;
    RAISE NOTICE 'PASS (e): cancelling FAN-0016 frees a WWE seat and FAN-0017 is then accepted';

    -- Same cancel message again (redelivery): same answer, no second log row
    SELECT * INTO r FROM cancel_reservation_by_request(v_req, 'FAN-0016', k_first);
    ASSERT r.outcome = 'CANCELLED', '4: redelivered cancel returned ' || r.outcome;
    ASSERT (SELECT count(*) FROM reservation_cancellation WHERE request_id = v_req) = 1,
           '4: redelivered cancel logged twice';
    -- A new cancel for the same request
    SELECT * INTO r FROM cancel_reservation_by_request(v_req, 'FAN-0016', gen_random_uuid());
    ASSERT r.outcome = 'ALREADY_CANCELLED', '4: second cancel returned ' || r.outcome;
    RAISE NOTICE 'PASS 4: a repeated cancel is idempotent; a new cancel for a released seat -> ALREADY_CANCELLED';

    -- Someone else's request
    v_req := pg_temp.req('FAN-0001', 'FF-49ERS-WP', 'ACCEPTED');
    SELECT * INTO r FROM cancel_reservation_by_request(v_req, 'FAN-0002', gen_random_uuid());
    ASSERT r.outcome = 'REJECTED_NOT_OWNER', '4: other attendee cancel returned ' || r.outcome;
    ASSERT EXISTS (SELECT 1 FROM reservation WHERE request_id = v_req), '4: seat was released by another attendee';
    -- A rejected request holds no seat
    v_req := pg_temp.req('FAN-0018', 'FF-WWE-HIST', 'REJECTED_CAPACITY');
    SELECT * INTO r FROM cancel_reservation_by_request(v_req, 'FAN-0018', gen_random_uuid());
    ASSERT r.outcome = 'REJECTED_NOT_ACCEPTED', '4: rejected-request cancel returned ' || r.outcome;
    RAISE NOTICE 'PASS 4: cancelling another attendee''s seat or a rejected request is refused';

    -- A late cancel can't remove a newer booking
    SELECT request_id INTO v_old FROM request_reservation('FAN-0002', 'FF-HEAT-WP');
    PERFORM cancel_reservation_by_request(v_old, 'FAN-0002', gen_random_uuid());
    SELECT request_id INTO v_new FROM request_reservation('FAN-0002', 'FF-HEAT-WP');
    ASSERT v_new <> v_old, '4: re-booking did not create a new request';
    SELECT * INTO r FROM cancel_reservation_by_request(v_old, 'FAN-0002', gen_random_uuid());
    ASSERT r.outcome = 'ALREADY_CANCELLED', '4: late cancel returned ' || r.outcome;
    ASSERT EXISTS (SELECT 1 FROM reservation WHERE request_id = v_new), '4: late cancel released the newer booking';
    RAISE NOTICE 'PASS 4: a late cancel of an old request leaves the newer booking in place';

    -- Unknown request
    BEGIN
        PERFORM cancel_reservation_by_request(999999999, 'FAN-0002', NULL);
        RAISE EXCEPTION 'FAIL 4: unknown request id was accepted';
    EXCEPTION WHEN no_data_found THEN
        RAISE NOTICE 'PASS 4: unknown request id -> no_data_found';
    END;

    -- The cancellation log can't be rewritten
    BEGIN
        UPDATE reservation_cancellation SET cancelled_at = now();
        RAISE EXCEPTION 'FAIL 4: a reservation_cancellation row was updated';
    EXCEPTION WHEN integrity_constraint_violation THEN
        RAISE NOTICE 'PASS 4: updating reservation_cancellation -> integrity_constraint_violation';
    END;
END $$;

-- ---------------------------------------------------------------------
-- 5. Retries and duplicate messages don't double-book (request_key)
-- ---------------------------------------------------------------------
DO $$
DECLARE
    k  uuid := gen_random_uuid();
    a  record;
    b  record;
    n  bigint;
BEGIN
    SELECT count(*) INTO n FROM reservation_request;
    SELECT * INTO a FROM request_reservation('FAN-0003', 'FF-HEAT-WP', 'web', NULL, k);
    SELECT * INTO b FROM request_reservation('FAN-0003', 'FF-HEAT-WP', 'web', NULL, k);
    ASSERT a.outcome = 'ACCEPTED', '5: first request returned ' || a.outcome;
    ASSERT a.request_id = b.request_id AND a.outcome = b.outcome, '5: same key gave a different answer';
    ASSERT (SELECT count(*) FROM reservation_request) = n + 1, '5: same key logged twice';
    RAISE NOTICE 'PASS 5: same request_key twice -> same request_id (%), one log row, one seat', a.request_id;

    BEGIN
        INSERT INTO reservation_request (event_id, attendee_id, outcome, request_key)
        SELECT event_id, attendee_id, 'REJECTED_DUPLICATE', request_key
          FROM reservation_request WHERE request_key = k;
        RAISE EXCEPTION 'FAIL 5: a second row with the same request_key was inserted';
    EXCEPTION WHEN unique_violation THEN
        RAISE NOTICE 'PASS 5: direct insert of a used request_key -> unique_violation';
    END;
END $$;

-- ---------------------------------------------------------------------
-- 6. Least-privilege roles (sql/04_roles.sql)
-- ---------------------------------------------------------------------
SET ROLE fanfest_web;
DO $$
BEGIN
    PERFORM 1 FROM v_event_availability LIMIT 1;
    PERFORM 1 FROM v_web_request LIMIT 1;
    BEGIN
        PERFORM 1 FROM event LIMIT 1;
        RAISE EXCEPTION 'FAIL 6: fanfest_web can read a table';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    BEGIN
        PERFORM request_reservation('FAN-0004', 'FF-HEAT-WP');
        RAISE EXCEPTION 'FAIL 6: fanfest_web can decide a request';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    PERFORM * FROM attendee_sign_in('nobody@fanfest.example', 'not-a-password');
    BEGIN
        PERFORM 1 FROM attendee_login LIMIT 1;
        RAISE EXCEPTION 'FAIL 6: fanfest_web can read password hashes';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    BEGIN
        PERFORM set_attendee_password('FAN-0001', 'web-set-password');
        RAISE EXCEPTION 'FAIL 6: fanfest_web can set a password';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    RAISE NOTICE 'PASS 6: fanfest_web can read the two views and check a sign-in, but no tables, hashes or decision functions';
END $$;
RESET ROLE;

SET ROLE fanfest_processor;
DO $$
DECLARE r record;
BEGIN
    SELECT * INTO r FROM request_reservation('FAN-0004', 'FF-HEAT-WP');
    ASSERT r.outcome = 'ACCEPTED', '6: processor request returned ' || r.outcome;
    BEGIN
        PERFORM 1 FROM v_web_request LIMIT 1;
        RAISE EXCEPTION 'FAIL 6: fanfest_processor can read a view';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    BEGIN
        DELETE FROM reservation;
        RAISE EXCEPTION 'FAIL 6: fanfest_processor can delete seats directly';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    BEGIN
        PERFORM cancel_reservation('FAN-0004', 'FF-HEAT-WP');
        RAISE EXCEPTION 'FAIL 6: fanfest_processor can call the operator cancel function';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    RAISE NOTICE 'PASS 6: fanfest_processor can call the decision functions, but read or change nothing directly';
END $$;
RESET ROLE;

-- ---------------------------------------------------------------------
-- 7. Invariants still hold after everything above
-- ---------------------------------------------------------------------
DO $$ BEGIN PERFORM pg_temp.check_invariants('7'); END $$;

-- ---------------------------------------------------------------------
-- 8. Sign-in (attendee_sign_in)
-- ---------------------------------------------------------------------
DO $$
DECLARE
    r record;
    i int;
BEGIN
    PERFORM set_attendee_password('FAN-0005', 'verify-pass-123');
    ASSERT (SELECT l.password_hash LIKE '$2a$10$%' AND l.password_hash <> 'verify-pass-123'
              FROM attendee_login l JOIN attendee a USING (attendee_id)
             WHERE a.attendee_code = 'FAN-0005'), '8: password not stored as a bcrypt hash';

    SELECT * INTO r FROM attendee_sign_in('FAN-0005', 'verify-pass-123');
    ASSERT r.outcome = 'OK' AND r.attendee_code = 'FAN-0005', '8: sign-in by attendee ID returned ' || r.outcome;
    SELECT * INTO r FROM attendee_sign_in('  Jonah.Whitcombe@FanFest.example ', 'verify-pass-123');
    ASSERT r.outcome = 'OK' AND r.first_name = 'Jonah', '8: sign-in by email (any case) returned ' || r.outcome;
    SELECT * INTO r FROM attendee_sign_in('fan-0005', 'wrong-password');
    ASSERT r.outcome = 'INVALID' AND r.attendee_code IS NULL, '8: wrong password returned ' || r.outcome;
    SELECT * INTO r FROM attendee_sign_in('nobody@fanfest.example', 'verify-pass-123');
    ASSERT r.outcome = 'INVALID', '8: unknown login returned ' || r.outcome;
    SELECT * INTO r FROM attendee_sign_in('TST-0001', 'verify-pass-123');
    ASSERT r.outcome = 'INVALID', '8: attendee without a password returned ' || r.outcome;
    RAISE NOTICE 'PASS 8: sign-in works by attendee ID or email; wrong password, unknown login and no password -> INVALID';

    -- A correct sign-in resets the count, so 4 more failures (5 in all would lock) still allow it
    PERFORM attendee_sign_in('FAN-0005', 'verify-pass-123');
    FOR i IN 1..4 LOOP PERFORM attendee_sign_in('FAN-0005', 'wrong-password'); END LOOP;
    SELECT * INTO r FROM attendee_sign_in('FAN-0005', 'verify-pass-123');
    ASSERT r.outcome = 'OK', '8: 4 failures should not lock, got ' || r.outcome;
    FOR i IN 1..5 LOOP PERFORM attendee_sign_in('FAN-0005', 'wrong-password'); END LOOP;
    SELECT * INTO r FROM attendee_sign_in('FAN-0005', 'verify-pass-123');
    ASSERT r.outcome = 'LOCKED', '8: 5 failures should lock, got ' || r.outcome;
    RAISE NOTICE 'PASS 8: 5 wrong passwords in a row lock the account, even against the right password';

    PERFORM set_attendee_password('FAN-0024', 'verify-pass-123');
    SELECT * INTO r FROM attendee_sign_in('FAN-0024', 'verify-pass-123');
    ASSERT r.outcome = 'INACTIVE', '8: inactive attendee returned ' || r.outcome;
    BEGIN
        PERFORM set_attendee_password('FAN-0005', 'short');
        RAISE EXCEPTION 'FAIL 8: a 5-character password was accepted';
    EXCEPTION WHEN invalid_parameter_value THEN NULL;
    END;
    RAISE NOTICE 'PASS 8: inactive attendee -> INACTIVE; passwords under 8 characters are refused';
END $$;

ROLLBACK;
\echo 'All checks passed. (Rolled back: no data was changed.)'
