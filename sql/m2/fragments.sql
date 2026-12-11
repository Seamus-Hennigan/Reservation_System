-- =====================================================================
-- Campus Fan Fest — Milestone 2: horizontal fragmentation of event by campus
--
-- Run (containers up):
--   docker exec reservation_db sh -c 'psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -f /docker-entrypoint-initdb.d/m2/fragments.sql'
--
-- Splits fanfest.event into two horizontal fragments, one per campus, as
-- if each campus kept its own events on its own server:
--     event_north = σ location = 'North Campus' (event)
--     event_south = σ location = 'South Campus' (event)
-- then proves the fragmentation is correct:
--     disjoint         no event is in both fragments
--     complete         every event is in one of them
--     reconstructable  event_north ∪ event_south gives back event, row for row
-- and runs one single-campus query and one cross-campus query.
--
-- fanfest itself is only read. The fragments are copies in their own schema,
-- fanfest_frag (the app roles can't see it), taken from one snapshot of the
-- database. They are kept so Q03 in q01_q03.sql can read them; run this file
-- again to refresh them after bookings change, or remove them with
--     DROP SCHEMA fanfest_frag CASCADE;
-- (The fragments' dataset_kind column uses the fanfest.dataset_kind type, so
-- a reset with Init_DB.py drops that column: run this file again afterwards.)
-- =====================================================================
\set ON_ERROR_STOP on
\pset footer off

-- One snapshot for building and proving the fragments: a booking made while
-- this runs can't make the copies and the checks disagree.
BEGIN ISOLATION LEVEL REPEATABLE READ;

DROP SCHEMA IF EXISTS fanfest_frag CASCADE;
CREATE SCHEMA fanfest_frag;

SELECT location_id AS north_id FROM fanfest.campus_location WHERE location_name = 'North Campus' \gset
SELECT location_id AS south_id FROM fanfest.campus_location WHERE location_name = 'South Campus' \gset

CREATE TABLE fanfest_frag.event_north AS SELECT * FROM fanfest.event WHERE location_id = :north_id;
CREATE TABLE fanfest_frag.event_south AS SELECT * FROM fanfest.event WHERE location_id = :south_id;

-- Each fragment only accepts its own campus, so they stay disjoint if edited.
ALTER TABLE fanfest_frag.event_north ADD PRIMARY KEY (event_id),
    ADD CONSTRAINT event_north_only_north CHECK (location_id = :north_id);
ALTER TABLE fanfest_frag.event_south ADD PRIMARY KEY (event_id),
    ADD CONSTRAINT event_south_only_south CHECK (location_id = :south_id);

\echo
\echo '== Fragments built (one row per relation) =='
SELECT 'fanfest.event' AS relation, count(*) AS events, 'all campuses' AS predicate FROM fanfest.event
UNION ALL
SELECT 'fanfest_frag.event_north', count(*), 'location_id = ' || :north_id || ' (North Campus)' FROM fanfest_frag.event_north
UNION ALL
SELECT 'fanfest_frag.event_south', count(*), 'location_id = ' || :south_id || ' (South Campus)' FROM fanfest_frag.event_south;

-- ---------------------------------------------------------------------
-- Proofs. Each check counts violations; 0 means it holds.
-- ---------------------------------------------------------------------
CREATE TEMP VIEW frag_checks AS
WITH recon AS (                                   -- reconstruction: the union of the fragments
    SELECT * FROM fanfest_frag.event_north
    UNION ALL
    SELECT * FROM fanfest_frag.event_south
)
SELECT 1 AS step, 'disjoint' AS property,
       'no event_id is in both event_north and event_south' AS rule,
       (SELECT count(*) FROM fanfest_frag.event_north n
          JOIN fanfest_frag.event_south s USING (event_id)) AS violations
UNION ALL
SELECT 2, 'complete',
       'the two predicates cover every campus in campus_location',
       (SELECT count(*) FROM fanfest.campus_location
         WHERE location_id NOT IN (:north_id, :south_id))
UNION ALL
SELECT 3, 'complete',
       'every row of fanfest.event is in a fragment',
       (SELECT count(*) FROM fanfest.event e
         WHERE NOT EXISTS (SELECT 1 FROM recon r WHERE r.event_id = e.event_id))
UNION ALL
SELECT 4, 'reconstructable',
       'event_north UNION ALL event_south = fanfest.event (every column, both directions)',
       (SELECT count(*) FROM (
            (SELECT * FROM fanfest.event EXCEPT ALL SELECT * FROM recon)
            UNION ALL
            (SELECT * FROM recon EXCEPT ALL SELECT * FROM fanfest.event)) diff)
UNION ALL
SELECT 5, 'reconstructable',
       'row counts add up: |event_north| + |event_south| = |event|',
       abs((SELECT count(*) FROM fanfest.event) - (SELECT count(*) FROM recon));

\echo
\echo '== Proof: disjoint, complete, reconstructable =='
SELECT step, property, rule, violations,
       CASE WHEN violations = 0 THEN 'PASS' ELSE 'FAIL' END AS result
  FROM frag_checks ORDER BY step;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM frag_checks WHERE violations <> 0) THEN
        RAISE EXCEPTION 'FAIL: the fragmentation is not correct (see the table above)';
    END IF;
    RAISE NOTICE 'PASS: event_north and event_south are disjoint, complete and reconstruct event';
END $$;

-- ---------------------------------------------------------------------
-- Single-campus query: answered by the North fragment alone (no other
-- campus is read). North Campus events still taking requests.
-- ---------------------------------------------------------------------
\echo
\echo '== Campus query: North Campus events with seats left (reads event_north only) =='
SELECT event_code, event_name, capacity, reserved_count,
       capacity - reserved_count AS seats_left, starts_at
  FROM fanfest_frag.event_north
 WHERE registration_open AND reserved_count < capacity
 ORDER BY starts_at;

-- ---------------------------------------------------------------------
-- Cross-campus query: needs both fragments at once. Attendees who hold a
-- confirmed seat at a North Campus event AND at a South Campus event.
-- ---------------------------------------------------------------------
\echo
\echo '== Cross-campus query: attendees holding seats on both campuses (event_north + event_south) =='
SELECT a.attendee_code,
       a.first_name || ' ' || a.last_name           AS attendee,
       string_agg(DISTINCT n.event_code, ', ')      AS north_seats,
       string_agg(DISTINCT s.event_code, ', ')      AS south_seats
  FROM fanfest.attendee a
  JOIN fanfest.reservation rn       ON rn.attendee_id = a.attendee_id
  JOIN fanfest_frag.event_north n   ON n.event_id = rn.event_id
  JOIN fanfest.reservation rs       ON rs.attendee_id = a.attendee_id
  JOIN fanfest_frag.event_south s   ON s.event_id = rs.event_id
 GROUP BY a.attendee_id, a.attendee_code, a.first_name, a.last_name
 ORDER BY a.attendee_code;

COMMIT;
\echo 'Fragments kept in schema fanfest_frag (run again to refresh; DROP SCHEMA fanfest_frag CASCADE to remove).'
