-- Whole-day time shift for the eval database (weatherbot_eval ONLY; run by
-- infra/07-seed-eval-db.sh right after the copy from production).
--
-- Every timestamptz and date column of every real table in the seeded
-- schemas moves forward by a whole number of days, so the newest sensor
-- reading lands within the last 24 hours. Whole days keep the local time of
-- day, so diurnal patterns stay realistic and "yesterday afternoon"
-- questions behave as they do in production.
--
-- A copy taken from a live production database is already current and the
-- shift is 0 days: nothing is rewritten. The shift is not zero only when
-- production's newest reading is a day or more old (an ingestion outage).
--
-- psql variable: seed_schemas, comma-separated, for example "public,best".

\set ON_ERROR_STOP on

-- Day arithmetic on timestamptz follows the session time zone. UTC has no
-- clock changes, so "N days" is exactly N times 24 hours.
SET TIME ZONE 'UTC';

SELECT floor(extract(epoch FROM (now() - max(observed_at))) / 86400)::int AS shift_days,
       max(observed_at) AS prod_max
  FROM public.sensor_readings \gset
SELECT :shift_days <> 0 AS do_shift \gset

\echo newest reading :prod_max, shifting every date and time by :shift_days day(s)

\if :do_shift
-- Two moves per table, not one, and all of a table's columns in the same
-- statement:
--   * A single "+ N days" fails on any table whose unique key holds the
--     column (most of them): Monday's row lands on Tuesday's key before
--     Tuesday's row has moved. Parking every row a century away first means
--     no move ever lands on an occupied key.
--   * Moving the columns one at a time breaks checks that compare two of
--     them (a window's end after its start).
-- The VACUUM between moves lets the second one reuse the space the first
-- one freed, which matters on a small instance disk.
SELECT format('UPDATE %I.%I SET %s', c.table_schema, c.table_name,
              string_agg(
                format(CASE c.data_type
                         WHEN 'date' THEN '%1$I = %1$I + (%2$s)'
                         ELSE '%1$I = %1$I + make_interval(days => %2$s)'
                       END, c.column_name, move.days),
                ', ' ORDER BY c.column_name)),
       format('VACUUM %I.%I', c.table_schema, c.table_name)
  FROM information_schema.columns c
  JOIN pg_namespace pn ON pn.nspname = c.table_schema
  JOIN pg_class pc ON pc.relnamespace = pn.oid AND pc.relname = c.table_name
 CROSS JOIN (VALUES (1, 36525), (2, :shift_days - 36525)) AS move(step, days)
 WHERE c.table_schema = ANY (string_to_array(:'seed_schemas', ','))
   AND c.data_type IN ('timestamp with time zone', 'date')
   AND pc.relkind = 'r'            -- real tables only, not views
 GROUP BY c.table_schema, c.table_name, move.step, move.days
 ORDER BY c.table_schema, c.table_name, move.step
\gexec
\endif

CREATE TABLE IF NOT EXISTS public.eval_meta (
  seeded_at        timestamptz NOT NULL DEFAULT now(),
  shift_days       integer     NOT NULL,
  prod_max_obs     timestamptz NOT NULL,
  note             text
);
INSERT INTO public.eval_meta (shift_days, prod_max_obs, note)
VALUES (:shift_days, :'prod_max',
        'seeded by infra/07-seed-eval-db.sh: dates and times are prod + shift_days');
