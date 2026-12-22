#!/usr/bin/env bash
# Seed (or re-seed) the eval database `weatherbot_eval` from production.
# Destructive to weatherbot_eval only; prod is read-only here.
# Re-run on demand whenever evals want fresh data (weatherbot#15).
#
# Pipeline:
#   1. Copy the schemas the evals need (SEED_SCHEMAS) from prod into a
#      recreated weatherbot_eval: one pg_dump snapshot, streamed through the
#      proxy straight into psql. Nothing is written to disk or to a bucket.
#      The production database also holds schemas that belong to other
#      projects; only the schemas named here are ever copied (weatherbot#84).
#   2. Deterministic TIME SHIFT (db/eval_time_shift.sql): every date and
#      time in the copied tables moves forward by a WHOLE number of days so
#      the newest sensor reading lands within the last 24h of the seed run.
#   3. Synthetic fixtures (db/eval_fixtures.sql): a known sensor gap and
#      known events at fixed offsets from "now", for estimate and
#      event-recall eval cases with computable ground truth. The fixtures
#      also FREEZE THE TOOLS' CLOCK (public.tool_now(), migration 010) one
#      minute after the copy's newest house reading, and stage an offline
#      outdoor sensor, still air and a silent rain gauge at that instant
#      for the current-conditions and rain cases.
#   4. Grants for the toolbox SA (re-applied every seed because the
#      database is recreated).
#
# Prereqs: gcloud (authed), cloud-sql-proxy, psql, and a pg_dump at least as
# new as the server's major version.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=env.sh
source "${SCRIPT_DIR}/env.sh"

EVAL_DB="${EVAL_DB:-weatherbot_eval}"

# Schemas to copy, space-separated. `public` is this project's own data;
# `best` is the best-estimate layer that the read tools serve. Add a schema
# here only when a tool or an eval case reads it.
SEED_SCHEMAS="${SEED_SCHEMAS:-public best}"
read -r -a SCHEMAS <<<"${SEED_SCHEMAS}"
SCHEMA_FLAGS=()
for s in "${SCHEMAS[@]}"; do
  # The names go into SQL below, so accept plain identifiers only.
  [[ "${s}" =~ ^[a-z_][a-z0-9_]*$ ]] || { echo "bad schema name: ${s}" >&2; exit 2; }
  SCHEMA_FLAGS+=(--schema="${s}")
done
SCHEMAS_CSV="$(IFS=,; echo "${SCHEMAS[*]}")"

gcloud config set project "${PROJECT_ID}" >/dev/null

echo "→ Seeding ${EVAL_DB} from ${SQL_DB_NAME} (instance ${SQL_INSTANCE}), schemas: ${SEED_SCHEMAS}"

# ─── 1. Proxy up ─────────────────────────────────────────────────────
PROXY_PORT="${PROXY_PORT:-15435}"
PROXY_LOG="$(mktemp -t weatherbot-eval-proxy.XXXXXX.log)"
cloud-sql-proxy --quota-project "${PROJECT_ID}" --port "${PROXY_PORT}" \
  "${CONNECTION_NAME}" >"${PROXY_LOG}" 2>&1 &
PROXY_PID=$!
trap 'kill "${PROXY_PID}" 2>/dev/null || true' EXIT

for _ in $(seq 1 30); do
  (echo > "/dev/tcp/127.0.0.1/${PROXY_PORT}") 2>/dev/null && break
  sleep 0.5
done

DB_PASSWORD="$(gcloud secrets versions access latest --secret="${SECRET_DB_PASSWORD}")"
PSQL=(psql -h 127.0.0.1 -p "${PROXY_PORT}" -U "${SQL_DB_USER}" -d "${EVAL_DB}" \
      -X -v ON_ERROR_STOP=1)

# ─── 2. Recreate the eval DB ─────────────────────────────────────────
# A plain DROP DATABASE fails while anything is connected, and the eval
# toolbox keeps a pooled connection open. DROP ... WITH (FORCE) (Postgres
# 13+) terminates those sessions as part of the drop, so there is no window
# for the pool to reconnect in.
echo "  → dropping and recreating ${EVAL_DB} (forced: closes the eval toolbox's connections)"
PGPASSWORD="${DB_PASSWORD}" psql -h 127.0.0.1 -p "${PROXY_PORT}" \
  -U "${SQL_DB_USER}" -d postgres -X -q -v ON_ERROR_STOP=1 \
  -c "DROP DATABASE IF EXISTS \"${EVAL_DB}\" WITH (FORCE);" \
  -c "CREATE DATABASE \"${EVAL_DB}\";"
# A new database arrives with an empty `public`; the copy brings its own.
PGPASSWORD="${DB_PASSWORD}" "${PSQL[@]}" -q -c "DROP SCHEMA IF EXISTS public;"

# ─── 3. Copy the listed schemas from prod ────────────────────────────
# Cloud SQL's server-side export cannot be limited to schemas (for Postgres
# it takes the whole database or one table), so the copy is a client-side
# pg_dump of exactly the schemas above, piped into psql. One dump is one
# snapshot, so the schemas are consistent with each other. About 1 GB
# passes through this machine; nothing is stored on it.
#
# pg_dump 17+ writes "SET transaction_timeout", a setting a Postgres 16
# server rejects. It is a session nicety in the dump's header, not data, so
# that one line is dropped.
echo "  → copying from ${SQL_DB_NAME} (one snapshot, streamed; about 20 minutes)..."
PGPASSWORD="${DB_PASSWORD}" pg_dump -h 127.0.0.1 -p "${PROXY_PORT}" \
    -U "${SQL_DB_USER}" -d "${SQL_DB_NAME}" \
    "${SCHEMA_FLAGS[@]}" --extension='*' --no-owner --no-privileges \
  | sed -e '1,40{/^SET transaction_timeout = /d;}' \
  | PGPASSWORD="${DB_PASSWORD}" "${PSQL[@]}" -q >/dev/null

# ─── 4. Whole-day time shift across the copied schemas ───────────────
echo "  → time shift (whole days)..."
PGPASSWORD="${DB_PASSWORD}" "${PSQL[@]}" -q -v seed_schemas="${SCHEMAS_CSV}" \
  -f "${ROOT_DIR}/db/eval_time_shift.sql"

# ─── 5. Synthetic fixtures ───────────────────────────────────────────
echo "  → applying synthetic fixtures..."
PGPASSWORD="${DB_PASSWORD}" "${PSQL[@]}" \
  -f "${ROOT_DIR}/db/eval_fixtures.sql"

# ─── 5b. Estimates for the fixture gap ───────────────────────────────
# The estimate eval cases need a recent day with both measured and
# estimated readings. Prod only has estimates where `fill-gaps --apply`
# was run by hand, which may be months ago, so fill the fixture sensor's
# recent gaps here, with the same code prod uses.
F1_SENSOR="$(PGPASSWORD="${DB_PASSWORD}" "${PSQL[@]}" -tA \
  -c "SELECT detail->>'sensor_id' FROM eval_fixtures WHERE fixture_id = 'F1_outdoor_gap'")"
if [[ -n "${F1_SENSOR}" ]]; then
  echo "  → estimating the fixture sensor's recent gaps (fill-gaps --apply on ${EVAL_DB})..."
  (cd "${ROOT_DIR}/ingest" && SQL_DB_NAME="${EVAL_DB}" \
     uv run --quiet weatherbot fill-gaps --sensor "${F1_SENSOR}" --days 10 --apply \
     | grep -E '^\[APPLIED\]' || true)
fi

# ─── 6. Grants for the toolbox SA (the database was recreated) ───────
# The copy carries no privileges (--no-privileges), so everything the eval
# toolbox may do is stated here.
SA_DB_USER="weatherbot-toolbox-sa@${PROJECT_ID}.iam"
echo "  → grants for ${SA_DB_USER}..."
GRANTS=(-c "GRANT CONNECT ON DATABASE \"${EVAL_DB}\" TO \"${SA_DB_USER}\";")
for s in "${SCHEMAS[@]}"; do
  GRANTS+=(
    -c "GRANT USAGE ON SCHEMA ${s} TO \"${SA_DB_USER}\";"
    -c "GRANT SELECT ON ALL TABLES IN SCHEMA ${s} TO \"${SA_DB_USER}\";"
    -c "GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA ${s} TO \"${SA_DB_USER}\";"
  )
done
GRANTS+=(
  -c "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO \"${SA_DB_USER}\";"
  -c "GRANT INSERT ON public.events TO \"${SA_DB_USER}\";"
)
PGPASSWORD="${DB_PASSWORD}" "${PSQL[@]}" "${GRANTS[@]}" >/dev/null

# ─── 7. Sanity report ────────────────────────────────────────────────
PGPASSWORD="${DB_PASSWORD}" "${PSQL[@]}" -t \
  -c "SELECT 'schemas: ' || string_agg(nspname, ', ' ORDER BY nspname) FROM pg_namespace WHERE nspname !~ '^pg_' AND nspname <> 'information_schema';" \
  -c "SELECT 'size: ' || pg_size_pretty(pg_database_size(current_database()));" \
  -c "SELECT 'readings: ' || count(*) || ', newest: ' || max(observed_at) FROM public.sensor_readings;" \
  -c "SELECT 'events: ' || count(*) FROM public.events;" \
  -c "SELECT 'meta: shift=' || shift_days || 'd seeded=' || seeded_at FROM public.eval_meta ORDER BY seeded_at DESC LIMIT 1;" \
  -c "SELECT 'tool clock frozen at: ' || public.tool_now();"

echo "✓ ${EVAL_DB} seeded."
