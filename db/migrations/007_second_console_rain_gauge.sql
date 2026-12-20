-- 007 — A second console with a rain gauge; aux channel 1.
--
-- On 2026-12-20 a second Ambient Weather console came online on the account.
-- It adds a tipping-bucket rain gauge and its own indoor sensors (the display
-- sits in the office), and it also RE-RECEIVES the sensors the primary
-- station already reports: the outdoor array, the aux temperature/humidity
-- channels and the PM2.5 sensor (same physical sensors — matched-minute
-- readings agree within rounding). `weatherbot sync` ingests every device on
-- the account, so the data arrived from the first report, but with no
-- assignments every sensor was labeled "Unassigned" and the duplicates were
-- active. See issue #67.
--
-- What this migration does:
--   1. sensors.mirror_of — lineage for duplicate receptions.
--   2. Aux channel 1 (temp1f / batt1) on the PRIMARY station: reported since
--      2026-09-25 but never in the catalog, so it lived only in polls.raw.
--      Registers it and backfills sensor_readings from polls.raw.
--   3. Second console (only when :'rain_station_mac' is non-empty):
--        - stations.timezone / first_seen_at (both arrived NULL);
--        - assignments + sensor rows: rain gauge → Outdoor, console indoor
--          sensors → Office, everything else → inactive mirrors;
--        - backfill of its newly-cataloged fields from polls.raw;
--        - retire the primary station's dead rain-gauge sensors;
--        - the office is no longer unmonitored;
--        - an install event carrying the test-tip / calibration caveat.
--
-- Mirrors are is_active = false AND reliable = false. That is an exclusion
-- switch, not a data-quality verdict: every consumer (latest_observation,
-- the outage report, gap fill, the `reliable = true` ask_data templates)
-- keys off one or both flags, and a mirror must stay out of all of them or
-- aggregates double-count. Their location is deliberately a string that
-- contains no real location name, so a `%outdoor%`-style pattern on the
-- range tools cannot pick them up either. The readings keep flowing: they
-- are a second receiver for the same sensors, which is exactly what a
-- future "repair primary-station gaps from the mirror" step needs.
--
-- Station MACs are never written in SQL. db/migrate.sh passes
--   -v station_mac="$STATION_MAC" -v rain_station_mac="$RAIN_STATION_MAC"
-- from the gitignored infra/env.sh. With no second station the variable is
-- empty and part 3 is skipped.

\if :{?rain_station_mac}
\else
  \set rain_station_mac ''
\endif

BEGIN;

-- ─── 1. Lineage column ──────────────────────────────────────────────────
ALTER TABLE sensors
  ADD COLUMN IF NOT EXISTS mirror_of text REFERENCES sensors(sensor_id);

COMMENT ON COLUMN sensors.mirror_of IS
  'sensor_id of the primary sensor when this row is a duplicate reception '
  'of the same physical sensor by another console. NULL for primaries.';

-- ─── 2. Aux channel 1 on the primary station ────────────────────────────
INSERT INTO sensor_assignments
  (station_id, field_name, sensor_kind, physical_location, reliable, notes)
VALUES
  (:'station_mac', 'temp1f', 'aux_temp_only', 'Aux 1 (unidentified)', true,
   'Aux channel 1 thermometer, first reported 2026-09-25. Its physical location has not been confirmed yet; rename this location once it is.'),
  (:'station_mac', 'batt1',  'aux_temp_only', 'Aux 1 (unidentified)', true, NULL)
ON CONFLICT (station_id, field_name) DO NOTHING;

INSERT INTO sensors
  (sensor_id, station_id, awn_field_name, measurement_type, physical_location,
   display_name, unit, sensor_kind, reliable, is_active, notes)
SELECT :'station_mac' || ':' || a.field_name, a.station_id, a.field_name,
       v.measurement_type, a.physical_location,
       a.physical_location || ' ' || v.suffix, v.unit, a.sensor_kind,
       a.reliable, true, a.notes
  FROM sensor_assignments a
  JOIN (VALUES ('temp1f', 'temperature', '°F', 'temperature'),
               ('batt1',  'battery',     'ok', 'battery (aux 1)'))
       AS v(field, measurement_type, unit, suffix) ON v.field = a.field_name
 WHERE a.station_id = :'station_mac'
ON CONFLICT (sensor_id) DO NOTHING;

INSERT INTO sensor_readings (sensor_id, observed_at, value)
SELECT :'station_mac' || ':' || f.field, p.observed_at,
       (p.raw ->> f.field)::double precision
  FROM polls p
  CROSS JOIN (VALUES ('temp1f'), ('batt1')) AS f(field)
 WHERE p.station_id = :'station_mac'
   AND p.raw ->> f.field IS NOT NULL
ON CONFLICT (sensor_id, observed_at) DO NOTHING;

UPDATE sensors s
   SET first_seen_at = COALESCE(s.first_seen_at, r.first_at),
       last_seen_at  = GREATEST(s.last_seen_at, r.last_at)
  FROM (SELECT sensor_id, min(observed_at) AS first_at, max(observed_at) AS last_at
          FROM sensor_readings
         WHERE sensor_id IN (:'station_mac' || ':temp1f', :'station_mac' || ':batt1')
         GROUP BY sensor_id) r
 WHERE s.sensor_id = r.sensor_id;

-- ─── 3. Second console ──────────────────────────────────────────────────
SELECT (:'rain_station_mac' <> '') AS has_rain_station \gset

\if :has_rain_station

-- The station row comes from `weatherbot sync` (it upserts every device on
-- the account). Fail loudly rather than record a half-applied migration.
SELECT EXISTS (SELECT 1 FROM stations WHERE mac_address = :'rain_station_mac')
       AS rain_station_known \gset
\if :rain_station_known
\else
DO $$ BEGIN
  RAISE EXCEPTION 'second station is not in `stations` yet: run `weatherbot sync` once, then re-run the migration';
END $$;
\endif

-- 3a. Station row: AWN's /devices info carries no timezone, and the first
-- upsert had no observation yet, so both columns arrived NULL. A NULL
-- timezone silently empties every `AT TIME ZONE st.timezone` day filter.
UPDATE stations
   SET timezone      = COALESCE(timezone, 'America/Los_Angeles'),
       first_seen_at = COALESCE(first_seen_at,
                         (SELECT min(observed_at) FROM polls
                           WHERE station_id = :'rain_station_mac'))
 WHERE mac_address = :'rain_station_mac';

-- 3b. Field map. measurement_type / unit / suffix mirror
-- ingest/weatherbot_ingest/sensors_catalog.py (the sync job re-derives them
-- from the catalog on every poll; they are here so the rows are right
-- immediately). role: 'primary' = new measurement, 'mirror' = same physical
-- sensor as the primary station's field of the same name, 'secondary' =
-- independent sensor for a quantity the primary station already reports.
CREATE TEMP TABLE _second_console_fields (
  field text PRIMARY KEY, measurement_type text, unit text, suffix text,
  kind text, location text, role text, notes text
) ON COMMIT DROP;

INSERT INTO _second_console_fields VALUES
  -- Rain gauge (new hardware).
  ('hourlyrainin',  'rain_rate',  'in/hr', 'rain (hourly)',        'rain', 'Outdoor', 'primary',
   'Tipping-bucket rain gauge installed 2026-12-20. Not yet calibrated: treat amounts as approximate.'),
  ('dailyrainin',   'rain_total', 'in',    'rain (daily total)',   'rain', 'Outdoor', 'primary',
   'Tipping-bucket rain gauge installed 2026-12-20. Not yet calibrated: treat amounts as approximate. About 0.25 in of the 2026-12-20 total came from manual tip tests around 3 PM Pacific, not rain.'),
  ('weeklyrainin',  'rain_total', 'in',    'rain (weekly total)',  'rain', 'Outdoor', 'primary',
   'Tipping-bucket rain gauge installed 2026-12-20. Not yet calibrated. Includes about 0.25 in of manual tip tests from install day.'),
  ('monthlyrainin', 'rain_total', 'in',    'rain (monthly total)', 'rain', 'Outdoor', 'primary',
   'Tipping-bucket rain gauge installed 2026-12-20. Not yet calibrated. Includes about 0.25 in of manual tip tests from install day.'),
  ('yearlyrainin',  'rain_total', 'in',    'rain (yearly total)',  'rain', 'Outdoor', 'primary',
   'Tipping-bucket rain gauge installed 2026-12-20. Not yet calibrated. Includes about 0.25 in of manual tip tests from install day.'),
  ('totalrainin',   'rain_total', 'in',    'rain (cumulative)',    'rain', 'Outdoor', 'primary',
   'Cumulative counter since the gauge was installed on 2026-12-20. Not yet calibrated. Starts about 0.25 in high: manual tip tests on install day.'),
  ('eventrainin',   'rain_total', 'in',    'rain (current event)', 'rain', 'Outdoor', 'primary',
   'Tipping-bucket rain gauge installed 2026-12-20. Not yet calibrated. Unlike the daily and cumulative counters, this one did not count the install-day tip tests.'),
  ('battrain',      'battery',    'ok',    'battery (rain gauge)', 'rain', 'Outdoor', 'primary', NULL),

  -- Console's own indoor sensors (the display sits in the office).
  ('tempinf',       'temperature', '°F', 'temperature', 'console_indoor', 'Office', 'primary',
   'Built-in sensor of the second console (display unit), which sits in the office.'),
  ('humidityin',    'humidity',    '%',  'humidity',    'console_indoor', 'Office', 'primary', NULL),
  ('dewpointin',    'dew_point',   '°F', 'dew point',   'console_indoor', 'Office', 'primary', NULL),
  ('feelslikein',   'feels_like',  '°F', 'feels-like',  'console_indoor', 'Office', 'primary', NULL),

  -- Independent barometer; the primary station's barometer stays the one
  -- pressure reading.
  ('baromrelin',    'pressure', 'inHg', 'pressure (relative)', 'console_indoor', 'Mirror (2nd console)', 'secondary',
   'Independent barometer in the second console. Secondary to the primary station''s barometer (reads about 0.05 inHg lower; neither is calibrated). Excluded from tools, reports and estimates.'),
  ('baromabsin',    'pressure', 'inHg', 'pressure (absolute)', 'console_indoor', 'Mirror (2nd console)', 'secondary',
   'Independent barometer in the second console. Secondary to the primary station''s barometer. Excluded from tools, reports and estimates.'),

  -- Duplicate receptions of the primary station's sensors.
  ('tempf',          'temperature',     '°F',    'temperature',          'outdoor',           'Mirror (2nd console)', 'mirror', NULL),
  ('humidity',       'humidity',        '%',     'humidity',             'outdoor',           'Mirror (2nd console)', 'mirror', NULL),
  ('dewpoint',       'dew_point',       '°F',    'dew point',            'outdoor',           'Mirror (2nd console)', 'mirror', NULL),
  ('feelslike',      'feels_like',      '°F',    'feels-like',           'outdoor',           'Mirror (2nd console)', 'mirror', NULL),
  ('windspeedmph',   'wind_speed',      'mph',   'wind speed',           'outdoor',           'Mirror (2nd console)', 'mirror', NULL),
  ('windgustmph',    'wind_gust',       'mph',   'wind gust',            'outdoor',           'Mirror (2nd console)', 'mirror', NULL),
  ('maxdailygust',   'wind_gust',       'mph',   'wind gust (daily max)', 'outdoor',          'Mirror (2nd console)', 'mirror', NULL),
  ('winddir',        'wind_direction',  '°',     'wind direction',       'outdoor',           'Mirror (2nd console)', 'mirror', NULL),
  ('solarradiation', 'solar_radiation', 'W/m²',  'solar radiation',      'outdoor',           'Mirror (2nd console)', 'mirror', NULL),
  ('uv',             'uv_index',        'UV',    'UV index',             'outdoor',           'Mirror (2nd console)', 'mirror', NULL),
  ('battout',        'battery',         'ok',    'battery (outdoor)',    'outdoor',           'Mirror (2nd console)', 'mirror', NULL),
  ('temp2f',         'temperature',     '°F',    'temperature',          'aux_temp_humidity', 'Mirror (2nd console)', 'mirror', NULL),
  ('humidity2',      'humidity',        '%',     'humidity',             'aux_temp_humidity', 'Mirror (2nd console)', 'mirror', NULL),
  ('dewpoint2',      'dew_point',       '°F',    'dew point',            'aux_temp_humidity', 'Mirror (2nd console)', 'mirror', NULL),
  ('feelslike2',     'feels_like',      '°F',    'feels-like',           'aux_temp_humidity', 'Mirror (2nd console)', 'mirror', NULL),
  ('batt2',          'battery',         'ok',    'battery (aux 2)',      'aux_temp_humidity', 'Mirror (2nd console)', 'mirror', NULL),
  ('temp1f',         'temperature',     '°F',    'temperature',          'aux_temp_only',     'Mirror (2nd console)', 'mirror', NULL),
  ('batt1',          'battery',         'ok',    'battery (aux 1)',      'aux_temp_only',     'Mirror (2nd console)', 'mirror', NULL),
  ('pm25',           'pm25',            'µg/m³', 'PM2.5',                'pm25',              'Mirror (2nd console)', 'mirror', NULL),
  ('pm25_24h',       'pm25',            'µg/m³', 'PM2.5 (24h avg)',      'pm25',              'Mirror (2nd console)', 'mirror', NULL),
  ('aqi_pm25',       'aqi',             'AQI',   'AQI',                  'pm25',              'Mirror (2nd console)', 'mirror', NULL),
  ('aqi_pm25_24h',   'aqi',             'AQI',   'AQI (24h avg)',        'pm25',              'Mirror (2nd console)', 'mirror', NULL),
  ('batt_25',        'battery',         'ok',    'battery (PM2.5)',      'pm25',              'Mirror (2nd console)', 'mirror', NULL);

UPDATE _second_console_fields
   SET notes = 'Duplicate reception: the second console hears the same physical sensor as the primary station (see mirror_of). Kept as a redundant feed; excluded from tools, reports and estimates. Not a data-quality flag.'
 WHERE role = 'mirror';

-- The sync job copies location / reliable / notes from sensor_assignments
-- into `sensors` on every poll, so the assignment is the durable source.
INSERT INTO sensor_assignments
  (station_id, field_name, sensor_kind, physical_location, reliable, notes)
SELECT :'rain_station_mac', field, kind, location, (role = 'primary'), notes
  FROM _second_console_fields
ON CONFLICT (station_id, field_name) DO UPDATE SET
  sensor_kind       = EXCLUDED.sensor_kind,
  physical_location = EXCLUDED.physical_location,
  reliable          = EXCLUDED.reliable,
  notes             = EXCLUDED.notes;

-- is_active and mirror_of are NOT touched by the sync job, so setting them
-- here is durable. Rows for fields the catalog only learns about in this
-- change (temp1f, batt1, battrain) are created here so the flags are in
-- place before the first reading arrives.
INSERT INTO sensors
  (sensor_id, station_id, awn_field_name, measurement_type, physical_location,
   display_name, unit, sensor_kind, reliable, is_active, retired_at, notes,
   mirror_of)
SELECT :'rain_station_mac' || ':' || f.field, :'rain_station_mac', f.field,
       f.measurement_type, f.location, f.location || ' ' || f.suffix, f.unit,
       f.kind, (f.role = 'primary'), (f.role = 'primary'), NULL, f.notes,
       CASE WHEN f.role = 'mirror'
            THEN (SELECT p.sensor_id FROM sensors p
                   WHERE p.sensor_id = :'station_mac' || ':' || f.field)
       END
  FROM _second_console_fields f
ON CONFLICT (sensor_id) DO UPDATE SET
  measurement_type  = EXCLUDED.measurement_type,
  physical_location = EXCLUDED.physical_location,
  display_name      = EXCLUDED.display_name,
  unit              = EXCLUDED.unit,
  sensor_kind       = EXCLUDED.sensor_kind,
  reliable          = EXCLUDED.reliable,
  is_active         = EXCLUDED.is_active,
  notes             = EXCLUDED.notes,
  mirror_of         = EXCLUDED.mirror_of;

-- 3c. Backfill the second console's newly-cataloged fields from polls.raw.
INSERT INTO sensor_readings (sensor_id, observed_at, value)
SELECT :'rain_station_mac' || ':' || f.field, p.observed_at,
       (p.raw ->> f.field)::double precision
  FROM polls p
  CROSS JOIN (VALUES ('temp1f'), ('batt1'), ('battrain')) AS f(field)
 WHERE p.station_id = :'rain_station_mac'
   AND p.raw ->> f.field IS NOT NULL
ON CONFLICT (sensor_id, observed_at) DO NOTHING;

UPDATE sensors s
   SET first_seen_at = COALESCE(s.first_seen_at, r.first_at),
       last_seen_at  = GREATEST(s.last_seen_at, r.last_at)
  FROM (SELECT sr.sensor_id, min(sr.observed_at) AS first_at,
               max(sr.observed_at) AS last_at
          FROM sensor_readings sr
          JOIN sensors x ON x.sensor_id = sr.sensor_id
         WHERE x.station_id = :'rain_station_mac'
         GROUP BY sr.sensor_id) r
 WHERE s.sensor_id = r.sensor_id;

-- 3d. The primary station's own rain gauge died long ago (its sensors are
-- already reliable = false; `eventrainin` still arrives stuck at its last
-- value). With a working gauge on the account they are superseded: retire
-- them so "latest" lookups stop returning the stuck value. History stays
-- queryable through the range tools.
UPDATE sensors
   SET is_active  = false,
       retired_at = COALESCE(retired_at, now())
 WHERE station_id = :'station_mac'
   AND sensor_kind = 'rain'
   AND reliable = false
   AND is_active;

-- 3e. The office now has a sensor (the second console's display).
DELETE FROM unmonitored_locations WHERE location = 'Office';

-- 3f. Put the install, the test tips and the calibration state on the
-- events timeline, where the agent looks for context on odd readings.
INSERT INTO events (occurred_at, note, category, source)
SELECT '2026-12-20 22:38:00+00',
       'Installed a new tipping-bucket rain gauge with a second console (the display is in the office). About 0.25 inches registered around 3 PM that day was manual tip testing, not rain. The gauge has not been calibrated yet.',
       'sensor', 'migration'
 WHERE NOT EXISTS (SELECT 1 FROM events
                    WHERE source = 'migration'
                      AND occurred_at = '2026-12-20 22:38:00+00');

\endif

COMMIT;
