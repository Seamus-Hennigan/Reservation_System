-- =====================================================================
-- Campus Fan Fest — Milestone 2 queries Q01-Q03
--
-- Run (containers up), after sql/m2/fragments.sql, which builds the campus
-- fragments Q03 reads:
--   docker exec reservation_db sh -c 'psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -f /docker-entrypoint-initdb.d/m2/q01_q03.sql'
--
--   Q01  join with a filter    door list for one event
--   Q02  aggregate report      requests, outcomes and seats per event
--   Q03  campus fragments      both campus fragments combined, per campus and in total
--
-- Read-only: every query is a SELECT.
-- =====================================================================
\set ON_ERROR_STOP on
\pset footer off
SET search_path = fanfest, public;

-- ---------------------------------------------------------------------
-- Q01  Join with a filter: the door list for WWE History Night.
--      Who holds a confirmed seat, booked when and through which channel.
--      Four tables joined; filtered to one event and to seats still held.
-- ---------------------------------------------------------------------
\echo
\echo '== Q01  Door list for FF-WWE-HIST (join reservation, reservation_request, attendee, event) =='
SELECT a.attendee_code,
       a.first_name || ' ' || a.last_name AS attendee,
       rr.channel,
       rr.outcome_detail                  AS seat,
       r.reserved_at
  FROM reservation r
  JOIN reservation_request rr ON rr.request_id  = r.request_id
  JOIN attendee a             ON a.attendee_id  = r.attendee_id
  JOIN event e                ON e.event_id     = r.event_id
 WHERE e.event_code = 'FF-WWE-HIST'
 ORDER BY r.reserved_at;

-- ---------------------------------------------------------------------
-- Q02  Aggregate report: per event, how many requests came in, how they
--      were decided, how many seats were cancelled, and how full it is.
--      Requests and cancellations are counted in separate subqueries
--      first, so joining them can't multiply the counts.
--      consistent = accepted - cancelled equals the seats held now.
-- ---------------------------------------------------------------------
\echo
\echo '== Q02  Requests, outcomes and seats per event (GROUP BY with FILTER) =='
WITH req AS (
    SELECT event_id,
           count(*)                                                      AS requests,
           count(*) FILTER (WHERE outcome = 'ACCEPTED')                  AS accepted,
           count(*) FILTER (WHERE outcome = 'REJECTED_CAPACITY')         AS rejected_full,
           count(*) FILTER (WHERE outcome = 'REJECTED_DUPLICATE')        AS rejected_duplicate,
           count(*) FILTER (WHERE outcome IN ('REJECTED_REGISTRATION_CLOSED',
                                              'REJECTED_ATTENDEE_INACTIVE')) AS rejected_other
      FROM reservation_request
     GROUP BY event_id
), canc AS (
    SELECT rr.event_id, count(*) AS cancelled
      FROM reservation_cancellation c
      JOIN reservation_request rr USING (request_id)
     GROUP BY rr.event_id
)
SELECT e.event_code,
       l.location_name                                      AS campus,
       coalesce(req.requests, 0)                            AS requests,
       coalesce(req.accepted, 0)                            AS accepted,
       coalesce(req.rejected_full, 0)                       AS rej_full,
       coalesce(req.rejected_duplicate, 0)                  AS rej_dup,
       coalesce(req.rejected_other, 0)                      AS rej_other,
       coalesce(canc.cancelled, 0)                          AS cancelled,
       e.reserved_count || '/' || e.capacity                AS seats_held,
       round(100.0 * e.reserved_count / e.capacity, 1)      AS fill_pct,
       coalesce(req.accepted, 0) - coalesce(canc.cancelled, 0) = e.reserved_count AS consistent
  FROM event e
  JOIN campus_location l ON l.location_id = e.location_id
  LEFT JOIN req  ON req.event_id  = e.event_id
  LEFT JOIN canc ON canc.event_id = e.event_id
 ORDER BY campus, fill_pct DESC, e.event_code;

-- ---------------------------------------------------------------------
-- Q03  Combining the campus fragments: event_north and event_south
--      (built by fragments.sql) brought back together with UNION ALL and
--      summarised per campus, with a grand total from ROLLUP.
-- ---------------------------------------------------------------------
DO $$
BEGIN
    IF to_regclass('fanfest_frag.event_north') IS NULL OR to_regclass('fanfest_frag.event_south') IS NULL THEN
        RAISE EXCEPTION 'Q03 reads the campus fragments. Run sql/m2/fragments.sql first.';
    END IF;
END $$;

\echo
\echo '== Q03  Both campus fragments combined (UNION ALL of event_north and event_south, ROLLUP) =='
WITH all_campuses AS (
    SELECT 'event_north' AS fragment, n.* FROM fanfest_frag.event_north n
    UNION ALL
    SELECT 'event_south' AS fragment, s.* FROM fanfest_frag.event_south s
)
SELECT CASE WHEN GROUPING(fragment) = 1 THEN 'both campuses' ELSE fragment END AS fragment,
       count(*)                                                     AS events,
       count(*) FILTER (WHERE registration_open AND reserved_count < capacity) AS open_with_seats,
       sum(capacity)                                                AS capacity,
       sum(reserved_count)                                          AS seats_held,
       sum(capacity - reserved_count)                               AS seats_left,
       round(100.0 * sum(reserved_count) / sum(capacity), 1)        AS fill_pct
  FROM all_campuses
 GROUP BY ROLLUP (fragment)
 ORDER BY GROUPING(fragment), fragment;

-- The fragments are a snapshot: check they still match the live table.
\echo
\echo '== Q03 check: do the fragments still match fanfest.event? =='
SELECT (SELECT count(*) FROM event)                                         AS live_events,
       (SELECT sum(reserved_count) FROM event)                              AS live_seats_held,
       (SELECT count(*) FROM fanfest_frag.event_north)
         + (SELECT count(*) FROM fanfest_frag.event_south)                  AS fragment_events,
       (SELECT coalesce(sum(reserved_count), 0) FROM fanfest_frag.event_north)
         + (SELECT coalesce(sum(reserved_count), 0) FROM fanfest_frag.event_south) AS fragment_seats_held,
       CASE WHEN NOT EXISTS (
                SELECT * FROM event
                EXCEPT ALL
                (SELECT * FROM fanfest_frag.event_north UNION ALL SELECT * FROM fanfest_frag.event_south))
             AND NOT EXISTS (
                (SELECT * FROM fanfest_frag.event_north UNION ALL SELECT * FROM fanfest_frag.event_south)
                EXCEPT ALL
                SELECT * FROM event)
            THEN 'fragments are current'
            ELSE 'fragments are out of date: run sql/m2/fragments.sql again' END AS status;
