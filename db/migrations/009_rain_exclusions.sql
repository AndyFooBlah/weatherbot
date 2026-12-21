-- Copyright 2026 Andrew Brook
-- Licensed under the Apache License, Version 2.0
--
-- 009 — Rain exclusion windows.
--
-- A tipping-bucket gauge counts any water that goes through it. Tip tests
-- when the gauge was installed, and measured water poured through it for
-- calibration, land in the counters exactly like rain. A caveat in the
-- sensor notes discloses that but does not correct it: every total whose
-- window spans the test (the day, the week, the month, the year) stays
-- high by the same amount. See issue #77.
--
-- rain_exclusions lists periods when the gauge's water was not rain. The
-- rain_total tool (agent/toolbox.yaml) skips counter increments that fall
-- in a window and reports what it left out (excluded_inches, with the
-- reasons), so a corrected total is still a disclosed one.
--
-- Semantics: a counter increment belongs to the reading that first shows
-- it. It is excluded when that reading's observed_at is AFTER from_ts and
-- AT OR BEFORE to_ts. Put the bounds between readings (they arrive every
-- five minutes) rather than on one.
--
-- The raw readings are never changed: the console's own running counters
-- (daily, weekly, monthly, yearly) and the cumulative counter still include
-- the water, and their sensor notes say so. Only rain_total corrects.
--
-- Part 2 seeds the install-day window and is skipped when no second
-- console is configured (:'rain_station_mac' empty; see migration 007).
-- On 2026-12-20 the cumulative counter stepped from 0 to 0.248 in at the
-- 23:05Z reading while the console's own event counter stayed at 0; rain
-- began with the 23:10Z reading. The owner confirmed the step was manual
-- tip tests and asked for it to be excluded.

\if :{?rain_station_mac}
\else
  \set rain_station_mac ''
\endif

BEGIN;

-- ─── 1. The table ─────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS rain_exclusions (
  exclusion_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  from_ts      timestamptz NOT NULL,
  to_ts        timestamptz NOT NULL,
  reason       text        NOT NULL,
  source       text        NOT NULL DEFAULT 'manual',
  created_at   timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT rain_exclusions_window_order CHECK (to_ts > from_ts),
  CONSTRAINT rain_exclusions_window_unique UNIQUE (from_ts, to_ts)
);

COMMENT ON TABLE rain_exclusions IS
  'Periods when water through the rain gauge was not rain (tip tests, calibration pours). rain_total skips counter increments whose reading falls in a window: observed_at > from_ts AND observed_at <= to_ts. Raw readings are not changed.';
COMMENT ON COLUMN rain_exclusions.from_ts IS 'Start of the window (exclusive). UTC.';
COMMENT ON COLUMN rain_exclusions.to_ts   IS 'End of the window (inclusive). UTC.';
COMMENT ON COLUMN rain_exclusions.reason  IS 'What the water was, in words the voice agent can say aloud.';
COMMENT ON COLUMN rain_exclusions.source  IS 'How the row was created: migration, manual, voice.';

-- ─── 2. Install-day tip tests (second console only) ───────────────────
SELECT (:'rain_station_mac' <> '') AS has_rain_station \gset
\if :has_rain_station

INSERT INTO rain_exclusions (from_ts, to_ts, reason, source)
VALUES ('2026-12-20 22:38:00+00', '2026-12-20 23:07:00+00',
        'manual tip tests while the gauge was being installed', 'migration')
ON CONFLICT ON CONSTRAINT rain_exclusions_window_unique DO NOTHING;

-- rain_total returns the cumulative counter's notes as gauge_notes. They
-- must describe the corrected total, not the raw counter: the old note
-- ("starts about 0.25 in high") would now be said about a figure that no
-- longer includes that water. sensor_assignments is the durable copy (the
-- sync re-applies it to sensors on every poll); sensors is updated too so
-- the change does not wait for the next poll.
UPDATE sensor_assignments
   SET notes = 'Cumulative counter since the gauge was installed on 2026-12-20. Not yet calibrated: treat amounts as approximate. The raw counter also counts water that was not rain (tip tests, calibration); rain_total leaves those periods out and reports them as excluded.'
 WHERE station_id = :'rain_station_mac'
   AND field_name = 'totalrainin';

UPDATE sensors
   SET notes = 'Cumulative counter since the gauge was installed on 2026-12-20. Not yet calibrated: treat amounts as approximate. The raw counter also counts water that was not rain (tip tests, calibration); rain_total leaves those periods out and reports them as excluded.'
 WHERE station_id = :'rain_station_mac'
   AND awn_field_name = 'totalrainin';

\endif

COMMIT;
