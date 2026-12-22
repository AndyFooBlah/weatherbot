-- Synthetic fixtures for the eval database (weatherbot_eval ONLY —
-- applied by infra/07-seed-eval-db.sh after the time-shifted prod
-- snapshot lands). Everything here is defined RELATIVE to now() so the
-- fixtures stay meaningful no matter when the DB is re-seeded, and the
-- eval harness can compute ground truth with the same expressions.
--
-- Fixture inventory (keep this list in sync with evals/ cases):
--   F1  known sensor GAP: the busiest outdoor temperature sensor loses
--       readings from 3 days ago 12:00 local to 3 days ago 18:00 local
--       (6h afternoon hole → gap-detection and estimate cases).
--   F2  three known events at fixed offsets (event-recall cases with
--       exact expected answers).
--   F1b the same six hours marked ESTIMATED in the eval copy of the
--       best-estimate layer (schema `best`, when it was seeded), so the
--       layer agrees with the raw table it sits on: a known recent day with
--       both measured and estimated hours.
--   F3  eval_fixtures manifest table recording what F1 deleted, so
--       ground-truth SQL never has to re-derive it.
--   F4  FROZEN CLOCK: public.tool_now() (migration 010) is replaced with
--       an instant one minute after the copy's newest house reading. A
--       seeded copy stops receiving readings, so against the real clock
--       every sensor would be "offline" twenty minutes after seeding. One
--       minute after, not at, the reading: in production a reading is
--       always older than now(), and a window that ends "now" (exclusive)
--       must still contain it. F5 and F6 are defined relative to this
--       instant, not to now().
--   F5  OUTDOOR SENSOR OFFLINE: the house's outdoor temperature, humidity,
--       dew point and feels-like sensors fall silent from the start of the
--       layer's newest hour, and that hour becomes an estimate in the
--       layer's copy. Current conditions for those four are then the
--       layer's estimate with sensor_offline = true; wind and pressure
--       stay live.
--   F6  CALM AIR: the newest wind speed and gust readings are set under the
--       still-air ceilings, with no new peak on the running daily maximum,
--       so the current wind speed is 0 and "corrected".
--   F7  RAIN GAUGE SILENT: the rain gauge's readings are removed from the
--       start of the hour that holds (frozen clock - 25 minutes), so at the
--       frozen clock it has been silent for 25 to 85 minutes. Any hour the
--       layer had already built for that time is marked a dry estimate.
--       rain_total reports gauge_offline for every window that reaches
--       past the gauge's last reading, and for no other window.

BEGIN;

CREATE TABLE IF NOT EXISTS eval_fixtures (
  fixture_id text PRIMARY KEY,
  detail     jsonb NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

-- F1: carve a 6-hour afternoon gap, 3 days ago, into the outdoor
-- temperature sensor with the most readings.
DO $$
DECLARE
  target_sensor text;
  gap_start timestamptz;
  gap_end   timestamptz;
  removed   integer;
  marked    integer := 0;
BEGIN
  SELECT r.sensor_id INTO target_sensor
    FROM sensor_readings r
    JOIN sensors s ON s.sensor_id = r.sensor_id
   WHERE s.physical_location = 'Outdoor'
     AND s.measurement_type = 'temperature'
     AND s.is_active AND s.reliable
   GROUP BY r.sensor_id
   ORDER BY count(*) DESC
   LIMIT 1;

  IF target_sensor IS NULL THEN
    RAISE EXCEPTION 'no outdoor temperature sensor found for fixture F1';
  END IF;

  gap_start := date_trunc('day', now() AT TIME ZONE 'America/Los_Angeles')::timestamp
                 AT TIME ZONE 'America/Los_Angeles'
               - interval '3 days' + interval '12 hours';
  gap_end := gap_start + interval '6 hours';

  DELETE FROM sensor_readings
   WHERE sensor_id = target_sensor
     AND observed_at >= gap_start
     AND observed_at <  gap_end;
  GET DIAGNOSTICS removed = ROW_COUNT;

  -- F1b: in production the layer never calls an hour "measured" when the
  -- raw table has no readings for it. The deletion above creates exactly
  -- that, so the same hours become estimates in the layer's copy. Each hour
  -- keeps its value (the mean of the readings just removed), which makes the
  -- "estimate" a realistic one with a known answer. Feels-like is computed
  -- from temperature, so it follows. best.daily is left as copied.
  IF to_regclass('best.hourly') IS NOT NULL THEN
    UPDATE best.hourly
       SET basis = 'estimated', source = 'neighbors', n_readings = 0,
           n_sources = 5, lo = value - 2, hi = value + 2
     WHERE metric IN ('temperature', 'feels_like')
       AND hour_start >= gap_start AND hour_start < gap_end
       AND basis IN ('measured', 'corrected');
    GET DIAGNOSTICS marked = ROW_COUNT;
  END IF;

  INSERT INTO eval_fixtures (fixture_id, detail)
  VALUES ('F1_outdoor_gap', jsonb_build_object(
            'sensor_id', target_sensor,
            'gap_start_utc', gap_start,
            'gap_end_utc', gap_end,
            'rows_removed', removed,
            'layer_hours_marked', marked))
  ON CONFLICT (fixture_id) DO UPDATE SET detail = EXCLUDED.detail;

  RAISE NOTICE 'F1: removed % rows from % between % and %; % layer hours marked estimated',
    removed, target_sensor, gap_start, gap_end, marked;
END $$;

-- F2: known events at fixed offsets from now (all source='eval_fixture'
-- so cases can filter them from organic seeded events).
DELETE FROM events WHERE source = 'eval_fixture';
INSERT INTO events (occurred_at, note, category, source) VALUES
  (date_trunc('hour', now()) - interval '2 days 3 hours',
   'Replaced the batteries in the outdoor sensor array',
   'sensor', 'eval_fixture'),
  (date_trunc('hour', now()) - interval '5 days 8 hours',
   'Cleaned the pool filter',
   'pool', 'eval_fixture'),
  (date_trunc('hour', now()) - interval '9 days 1 hour',
   'Power outage for about twenty minutes',
   'power', 'eval_fixture');

INSERT INTO eval_fixtures (fixture_id, detail)
VALUES ('F2_known_events', jsonb_build_object(
          'count', 3,
          'offsets', jsonb_build_array('2d3h', '5d8h', '9d1h')))
ON CONFLICT (fixture_id) DO UPDATE SET detail = EXCLUDED.detail;

-- F4 to F7: the frozen clock and the state of the outdoor sensors at it.
DO $$
DECLARE
  has_layer   boolean := to_regclass('best.house_sensors') IS NOT NULL
                         AND to_regclass('best.hourly') IS NOT NULL;
  frozen      timestamptz;
  silent_from timestamptz;
  silenced    text[];
  removed     integer := 0;
  marked      integer := 0;
  speed_id    text;
  gust_id     text;
  gauge_id    text;
  gauge_from  timestamptz;
  peak_id     text;
  newest      timestamptz;
BEGIN
  -- F4. One minute after the newest reading of the house's own outdoor
  -- sensors; without the layer, of the newest reading of all.
  IF has_layer THEN
    SELECT max(r.observed_at) INTO frozen
      FROM best.house_sensors hs
      JOIN latest_sensor_readings r ON r.sensor_id = hs.sensor_id;
  END IF;
  IF frozen IS NULL THEN
    SELECT max(observed_at) INTO frozen FROM latest_sensor_readings;
  END IF;
  IF frozen IS NULL THEN
    RAISE EXCEPTION 'no readings at all: cannot freeze the clock';
  END IF;
  frozen := frozen + interval '1 minute';

  EXECUTE format(
    'CREATE OR REPLACE FUNCTION public.tool_now() RETURNS timestamptz '
    'LANGUAGE sql STABLE PARALLEL SAFE AS %L',
    format('SELECT %L::timestamptz', frozen));

  INSERT INTO eval_fixtures (fixture_id, detail)
  VALUES ('F4_frozen_clock', jsonb_build_object('tool_now_utc', frozen))
  ON CONFLICT (fixture_id) DO UPDATE SET detail = EXCLUDED.detail;
  RAISE NOTICE 'F4: tool_now() frozen at %', frozen;

  IF NOT has_layer THEN
    RAISE NOTICE 'F5, F6 skipped: the best-estimate layer was not seeded';
    RETURN;
  END IF;

  -- F5. Silent from the start of the layer's newest hour of temperature.
  -- The layer falls back to an hour that began at most three hours ago, so
  -- a layer that was behind at seed time cannot stage this.
  SELECT max(hour_start) INTO silent_from
    FROM best.hourly
   WHERE metric = 'temperature' AND basis <> 'none' AND hour_start < frozen;

  IF silent_from IS NULL OR silent_from < frozen - interval '3 hours' THEN
    RAISE NOTICE 'F5 skipped: the layer''s newest hour (%) is more than three hours before %',
      silent_from, frozen;
  ELSE
    SELECT array_agg(sensor_id ORDER BY metric) INTO silenced
      FROM best.house_sensors
     WHERE metric IN ('temperature', 'humidity', 'dew_point', 'feels_like');

    DELETE FROM sensor_readings
     WHERE sensor_id = ANY (silenced)
       AND observed_at >= silent_from;
    GET DIAGNOSTICS removed = ROW_COUNT;

    -- As in F1b: the layer never calls an hour "measured" when the raw
    -- table has no readings for it. Each hour keeps its value.
    UPDATE best.hourly
       SET basis = 'estimated', source = 'neighbors', n_readings = 0,
           n_sources = 5, lo = value - 2, hi = value + 2
     WHERE metric IN ('temperature', 'humidity', 'dew_point', 'feels_like')
       AND hour_start >= silent_from
       AND basis IN ('measured', 'corrected');
    GET DIAGNOSTICS marked = ROW_COUNT;

    INSERT INTO eval_fixtures (fixture_id, detail)
    VALUES ('F5_outdoor_sensor_offline', jsonb_build_object(
              'sensor_ids', to_jsonb(silenced),
              'silent_from_utc', silent_from,
              'rows_removed', removed,
              'layer_hours_marked', marked))
    ON CONFLICT (fixture_id) DO UPDATE SET detail = EXCLUDED.detail;
    RAISE NOTICE 'F5: % sensors silent from % (% rows removed, % layer hours marked estimated)',
      coalesce(array_length(silenced, 1), 0), silent_from, removed, marked;
  END IF;

  -- F6. Still air at the frozen instant. 3.8 mph is what the anemometer
  -- reads when nothing moves; both values sit under the single-reading
  -- ceilings the layer measures (a little over 5 mph).
  SELECT sensor_id INTO speed_id FROM best.house_sensors WHERE metric = 'wind_speed';
  SELECT sensor_id, peak_sensor_id INTO gust_id, peak_id
    FROM best.house_sensors WHERE metric = 'wind_gust';

  UPDATE sensor_readings SET value = 3.8
   WHERE sensor_id = speed_id
     AND observed_at = (SELECT max(observed_at) FROM sensor_readings WHERE sensor_id = speed_id);
  UPDATE sensor_readings SET value = 4.5
   WHERE sensor_id = gust_id
     AND observed_at = (SELECT max(observed_at) FROM sensor_readings WHERE sensor_id = gust_id);

  -- No new peak between the last two readings of the running daily maximum.
  IF peak_id IS NOT NULL THEN
    SELECT max(observed_at) INTO newest FROM sensor_readings WHERE sensor_id = peak_id;
    UPDATE sensor_readings r
       SET value = prev.value
      FROM (SELECT value FROM sensor_readings
             WHERE sensor_id = peak_id AND observed_at < newest
             ORDER BY observed_at DESC LIMIT 1) prev
     WHERE r.sensor_id = peak_id AND r.observed_at = newest;
  END IF;

  INSERT INTO eval_fixtures (fixture_id, detail)
  VALUES ('F6_calm_air', jsonb_build_object(
            'wind_speed_mph', 3.8, 'wind_gust_mph', 4.5))
  ON CONFLICT (fixture_id) DO UPDATE SET detail = EXCLUDED.detail;
  RAISE NOTICE 'F6: newest wind speed and gust readings set to still air';

  -- F7. The rain gauge, silent at the frozen instant. The hour is chosen
  -- so that the silence is always longer than the 20 minutes after which
  -- the layer and rain_total call a gauge silent.
  gauge_from := date_trunc('hour', frozen - interval '25 minutes', 'UTC');
  SELECT sensor_id INTO gauge_id FROM best.house_sensors WHERE metric = 'rain';
  IF gauge_id IS NULL THEN
    RAISE NOTICE 'F7 skipped: the layer names no rain gauge';
  ELSE
    DELETE FROM sensor_readings
     WHERE sensor_id = gauge_id
       AND observed_at >= gauge_from;
    GET DIAGNOSTICS removed = ROW_COUNT;

    -- As in F1b and F5: no hour is "measured" without readings. A dry
    -- estimate keeps every rainfall total in the copy what the gauge's
    -- remaining readings say it is.
    UPDATE best.hourly
       SET basis = 'estimated', source = 'neighbors', value = 0,
           lo = 0, hi = 0, n_readings = 0, n_sources = 5,
           private_only = false
     WHERE metric = 'rain'
       AND hour_start >= gauge_from
       AND basis <> 'none';
    GET DIAGNOSTICS marked = ROW_COUNT;

    INSERT INTO eval_fixtures (fixture_id, detail)
    VALUES ('F7_rain_gauge_silent', jsonb_build_object(
              'silent_from_utc', gauge_from,
              'rows_removed', removed,
              'layer_hours_marked', marked))
    ON CONFLICT (fixture_id) DO UPDATE SET detail = EXCLUDED.detail;
    RAISE NOTICE 'F7: rain gauge silent from % (% rows removed, % layer hours marked estimated)',
      gauge_from, removed, marked;
  END IF;
END $$;

COMMIT;
