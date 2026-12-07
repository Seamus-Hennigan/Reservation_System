-- =====================================================================
-- Campus Fan Fest — REFERENCE DATA (locations, events, attendees)
-- Every name, code and email below is invented for instruction only.
-- Emails use the reserved example domain fanfest.example.
-- =====================================================================
SET search_path = fanfest, public;

INSERT INTO campus_location (location_name) VALUES
  ('North Campus'),
  ('South Campus');

-- ---------------------------------------------------------------------
-- Events
--   * 3 REQUIRED_DEMO events (exact names, locations, capacities)
--   * 1 ADDITIONAL_DEMO event with registration closed
--   * 1 TEST_FIXTURE event (capacity 3) for concurrency experiments
-- ---------------------------------------------------------------------
INSERT INTO event (event_code, event_name, location_id, capacity, starts_at, registration_open, dataset_kind)
SELECT v.code, v.name, l.location_id, v.cap, v.starts::timestamptz, v.open, v.kind::dataset_kind
FROM (VALUES
  ('FF-49ERS-WP',  'San Francisco 49ers Fan Watch Party',                 'North Campus', 49, '2027-02-06 18:00-05', true,  'REQUIRED_DEMO'),
  ('FF-HEAT-WP',   'Miami Heat Fan Watch Party',                          'South Campus', 30, '2027-02-11 19:30-05', true,  'REQUIRED_DEMO'),
  ('FF-WWE-HIST',  'WWE History Night: Ric Flair Career Discussion',      'North Campus', 16, '2027-02-13 17:00-05', true,  'REQUIRED_DEMO'),
  ('FF-TRIVIA',    'Fan Fest Sports Trivia Night',                        'South Campus', 25, '2027-02-20 18:30-05', false, 'ADDITIONAL_DEMO'),
  ('TST-CONC-3',   '[TEST FIXTURE] Concurrency Check - Capacity 3',       'North Campus',  3, '2027-03-01 12:00-05', true,  'TEST_FIXTURE')
) AS v(code, name, loc, cap, starts, open, kind)
JOIN campus_location l ON l.location_name = v.loc;

-- ---------------------------------------------------------------------
-- 24 fictional demo attendees (FAN-0024 is inactive on purpose)
-- ---------------------------------------------------------------------
INSERT INTO attendee (attendee_code, first_name, last_name, email, is_active) VALUES
  ('FAN-0001', 'Avery',    'Quinlan',     'avery.quinlan@fanfest.example',     true),
  ('FAN-0002', 'Marisol',  'Okonjo',      'marisol.okonjo@fanfest.example',    true),
  ('FAN-0003', 'Devon',    'Hartwell',    'devon.hartwell@fanfest.example',    true),
  ('FAN-0004', 'Priya',    'Castellano',  'priya.castellano@fanfest.example',  true),
  ('FAN-0005', 'Jonah',    'Whitcombe',   'jonah.whitcombe@fanfest.example',   true),
  ('FAN-0006', 'Leilani',  'Brandt',      'leilani.brandt@fanfest.example',    true),
  ('FAN-0007', 'Mateo',    'Lindqvist',   'mateo.lindqvist@fanfest.example',   true),
  ('FAN-0008', 'Hana',     'Petrova',     'hana.petrova@fanfest.example',      true),
  ('FAN-0009', 'Tobias',   'Mwangi',      'tobias.mwangi@fanfest.example',     true),
  ('FAN-0010', 'Rosalind', 'Achterberg',  'rosalind.achterberg@fanfest.example', true),
  ('FAN-0011', 'Kenji',    'Halvorsen',   'kenji.halvorsen@fanfest.example',   true),
  ('FAN-0012', 'Imani',    'Delacroix',   'imani.delacroix@fanfest.example',   true),
  ('FAN-0013', 'Soren',    'Vasquez',     'soren.vasquez@fanfest.example',     true),
  ('FAN-0014', 'Talia',    'Brennecke',   'talia.brennecke@fanfest.example',   true),
  ('FAN-0015', 'Omar',     'Fairweather', 'omar.fairweather@fanfest.example',  true),
  ('FAN-0016', 'Greta',    'Nakamura',    'greta.nakamura@fanfest.example',    true),
  ('FAN-0017', 'Rafael',   'Oduya',       'rafael.oduya@fanfest.example',      true),
  ('FAN-0018', 'Wren',     'Kowalczyk',   'wren.kowalczyk@fanfest.example',    true),
  ('FAN-0019', 'Dmitri',   'Ashcombe',    'dmitri.ashcombe@fanfest.example',   true),
  ('FAN-0020', 'Noor',     'Valentin',    'noor.valentin@fanfest.example',     true),
  ('FAN-0021', 'Cassius',  'Abernethy',   'cassius.abernethy@fanfest.example', true),
  ('FAN-0022', 'Yara',     'Lindholm',    'yara.lindholm@fanfest.example',     true),
  ('FAN-0023', 'Felix',    'Oyelaran',    'felix.oyelaran@fanfest.example',    true),
  ('FAN-0024', 'Juniper',  'Mbatha',      'juniper.mbatha@fanfest.example',    false);

-- ---------------------------------------------------------------------
-- 10 clearly labeled TEST FIXTURE attendees for concurrency tests
-- ---------------------------------------------------------------------
INSERT INTO attendee (attendee_code, first_name, last_name, email, is_test_fixture)
SELECT format('TST-%s', lpad(g::text, 4, '0')),
       'Fixture',
       format('User %s', lpad(g::text, 2, '0')),
       format('fixture.user%s@fanfest.example', lpad(g::text, 2, '0')),
       true
FROM generate_series(1, 10) AS g;
