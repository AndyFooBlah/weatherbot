-- Copyright 2026 Andrew Brook
-- Licensed under the Apache License, Version 2.0
--
-- 010 — The clock the curated tools read.
--
-- latest_observation (agent/toolbox.yaml) asks the best-estimate layer for
-- the outdoor weather "as of now" and calls a sensor offline when it has not
-- reported for 20 minutes. Both need one clock.
--
-- In production that clock is the real one, and this function is all it is.
-- The eval database is a copy that stops receiving readings the moment it
-- is seeded, so against the real clock every sensor in it would be offline
-- within 20 minutes. Its seeder (db/eval_fixtures.sql) replaces this
-- function with the instant of the copy's newest house reading. No tool
-- reads now() for "current conditions" directly; they read tool_now().

BEGIN;

CREATE OR REPLACE FUNCTION public.tool_now() RETURNS timestamptz
LANGUAGE sql STABLE PARALLEL SAFE
AS $$ SELECT now() $$;

COMMENT ON FUNCTION public.tool_now() IS
  'The instant the curated tools treat as now. Production: now(). The eval database freezes it at seed time.';

COMMIT;
