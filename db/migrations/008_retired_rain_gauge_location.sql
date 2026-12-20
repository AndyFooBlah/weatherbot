-- 008 — Give the dead rain gauge its own location label.
--
-- Migration 007 retired the primary station's old rain-gauge sensors
-- (is_active = false) once a working gauge existed. That is enough for
-- "latest" lookups, but the range tools (observations_in_range,
-- summarize_period) filter by location and measurement type only, not by
-- is_active — deliberately, so retired sensors' history stays queryable.
-- With both gauges labeled "Outdoor", a rain query over any window returned
-- two sensors with the same display name, one of them the old gauge's
-- `eventrainin`, which still arrives stuck at its last value (≈258 in).
--
-- Same remedy as the retired pool sensor ("Pool (retired)"): a distinct
-- location, so `location = 'Outdoor'` means the working gauge only and the
-- old one's 2024-08 → 2025-06 history is asked for by name.
--
-- The sync job re-derives sensors.physical_location / display_name from
-- sensor_assignments on every poll, so both tables are updated.

BEGIN;

UPDATE sensor_assignments
   SET physical_location = 'Outdoor (retired gauge)'
 WHERE station_id = :'station_mac'
   AND sensor_kind = 'rain'
   AND reliable = false
   AND physical_location = 'Outdoor';

UPDATE sensors
   SET physical_location = 'Outdoor (retired gauge)',
       display_name = 'Outdoor (retired gauge) ' || substr(display_name, length('Outdoor ') + 1)
 WHERE station_id = :'station_mac'
   AND sensor_kind = 'rain'
   AND reliable = false
   AND physical_location = 'Outdoor';

COMMIT;
