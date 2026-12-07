-- =====================================================================
-- Campus Fan Fest — RESERVATION REQUEST SCENARIOS
-- Every request goes through request_reservation(), so the outcome is
-- decided by the database rules, not hard-coded.
--
-- Scenario map
--   WWE History Night (cap 16)  FAN-0001..0016 accepted -> FULL
--                               FAN-0017, FAN-0018      -> REJECTED_CAPACITY
--                               FAN-0003 again          -> REJECTED_DUPLICATE
--   49ers Watch Party (cap 49)  FAN-0001..0022 accepted
--                               FAN-0005, FAN-0012 again -> REJECTED_DUPLICATE
--                               FAN-0024 (inactive)      -> REJECTED_ATTENDEE_INACTIVE
--   Heat Watch Party  (cap 30)  FAN-0010..0023 accepted
--                               FAN-0015 again           -> REJECTED_DUPLICATE
--                               FAN-0024 (inactive)      -> REJECTED_ATTENDEE_INACTIVE
--   Sports Trivia (closed)      FAN-0002, FAN-0019       -> REJECTED_REGISTRATION_CLOSED
-- =====================================================================
SET search_path = fanfest, public;

CREATE TEMP TABLE demo_request (
    seq           int  PRIMARY KEY,
    attendee_code text NOT NULL,
    event_code    text NOT NULL,
    channel       text NOT NULL DEFAULT 'web'
);

-- WWE History Night: fill to capacity, then overflow + a duplicate
INSERT INTO demo_request (seq, attendee_code, event_code, channel)
SELECT 100 + g, format('FAN-%s', lpad(g::text, 4, '0')), 'FF-WWE-HIST',
       CASE WHEN g % 3 = 0 THEN 'mobile' ELSE 'web' END
FROM generate_series(1, 16) g;
INSERT INTO demo_request VALUES
  (117, 'FAN-0017', 'FF-WWE-HIST', 'web'),
  (118, 'FAN-0018', 'FF-WWE-HIST', 'kiosk'),
  (119, 'FAN-0003', 'FF-WWE-HIST', 'mobile');

-- 49ers Watch Party
INSERT INTO demo_request (seq, attendee_code, event_code, channel)
SELECT 200 + g, format('FAN-%s', lpad(g::text, 4, '0')), 'FF-49ERS-WP',
       CASE WHEN g % 4 = 0 THEN 'kiosk' ELSE 'web' END
FROM generate_series(1, 22) g;
INSERT INTO demo_request VALUES
  (223, 'FAN-0005', 'FF-49ERS-WP', 'mobile'),
  (224, 'FAN-0012', 'FF-49ERS-WP', 'web'),
  (225, 'FAN-0024', 'FF-49ERS-WP', 'web');

-- Heat Watch Party
INSERT INTO demo_request (seq, attendee_code, event_code, channel)
SELECT 300 + g, format('FAN-%s', lpad(g::text, 4, '0')), 'FF-HEAT-WP', 'web'
FROM generate_series(10, 23) g;
INSERT INTO demo_request VALUES
  (330, 'FAN-0015', 'FF-HEAT-WP', 'mobile'),
  (331, 'FAN-0024', 'FF-HEAT-WP', 'web');

-- Closed event
INSERT INTO demo_request VALUES
  (400, 'FAN-0002', 'FF-TRIVIA', 'web'),
  (401, 'FAN-0019', 'FF-TRIVIA', 'mobile');

-- Execute strictly in seq order with deterministic, increasing timestamps
DO $$
DECLARE d record;
BEGIN
    FOR d IN SELECT * FROM demo_request ORDER BY seq LOOP
        PERFORM request_reservation(
            d.attendee_code, d.event_code, d.channel,
            timestamptz '2027-01-10 09:00-05' + d.seq * interval '1 minute');
    END LOOP;
END $$;

DROP TABLE demo_request;

-- Show what happened
SELECT request_id, requested_at, attendee_code, event_code, channel, outcome, outcome_detail
FROM v_request_log
ORDER BY request_id;
