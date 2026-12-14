#!/usr/bin/env bash
# Offers Stage C: local Postgres test run (never touches Supabase).
#   PGPORT=55436 bash tests/sql/offers_stage_c/run.sh
# Builds the Stage B test database, applies Stage C on top, then re-runs the
# whole Stage B suite (34 regression scenarios x4, B1-B48, C1-C4) and the
# Stage C tests (S0-S21, C5-C6).
set -uo pipefail
cd "$(dirname "$0")/../../.."
PGBIN="${PGBIN:-/c/Program Files/PostgreSQL/17/bin}"
PGPORT="${PGPORT:-55434}"
DB=offers_stage_c_test
PSQLBIN="$PGBIN/psql"; [ -x "$PSQLBIN" ] || PSQLBIN="$PGBIN/psql.exe"
psqlq() { "$PSQLBIN" -p "$PGPORT" -U postgres -X -q -v ON_ERROR_STOP=1 "$@"; }

run() { # run <db> <file>: stop the whole run on any error
  echo "== $2"
  local out; out=$(psqlq -d "$1" -f "$2" 2>&1); local rc=$?
  printf '%s\n' "$out" | grep -v -e 'does not exist, skipping' -e '^ t_regress' -e '^-----' -e '^ *$' -e '^(1 row)' | sed 's/^psql:[^ ]* //'
  if [ $rc -ne 0 ]; then echo "FAILED: $2"; exit 1; fi
}

psqlq -d postgres -c "DROP DATABASE IF EXISTS $DB" -c "DROP DATABASE IF EXISTS ${DB}_guard" -c "CREATE DATABASE $DB" || exit 1

run $DB tests/sql/offers_stage_b/00_stub_schema.sql
run $DB drizzle/migrations/0001_payment_first_member_checkout.sql
run $DB supabase/migrations/20261006000000_member_price_when_registration_off.sql
run $DB supabase/migrations/20261101000000_express_delivery.sql
run $DB supabase/migrations/20261103200000_offers_stage_a.sql
run $DB tests/sql/offers_stage_b/05_harness.sql
run $DB tests/sql/offers_stage_b/06_baseline.sql

# Guard: Stage C refuses to run without Stage B and changes nothing.
psqlq -d postgres -c "CREATE DATABASE ${DB}_guard TEMPLATE $DB" || exit 1
echo "== guard: Stage C without Stage B"
if out=$(psqlq -d ${DB}_guard -f supabase/migrations/20261214100000_offers_stage_c_customer.sql 2>&1); then
  echo "FAILED: Stage C ran without Stage B"; exit 1
fi
printf '%s\n' "$out" | grep -q "Offers Stage B missing" || { echo "FAILED: unexpected guard output: $out"; exit 1; }
[ "$(psqlq -d ${DB}_guard -Atc "select count(*) from information_schema.columns where table_name = 'offers' and column_name = 'banner_image_url'")" = "0" ] || { echo "FAILED: guard left columns behind"; exit 1; }
[ "$(psqlq -d ${DB}_guard -Atc "select count(*) from pg_proc where proname = 'get_cart_offer_preview'")" = "0" ] || { echo "FAILED: guard left functions behind"; exit 1; }
echo "guard ok (refused, nothing changed)"
psqlq -d postgres -c "DROP DATABASE ${DB}_guard"

run $DB supabase/migrations/20261104100000_offers_stage_b_pricing.sql
run $DB supabase/migrations/20261214100000_offers_stage_c_customer.sql
echo "== re-run of the Stage C migration (must succeed and change nothing)"
run $DB supabase/migrations/20261214100000_offers_stage_c_customer.sql

# Stage B suite, unchanged, now running on the Stage C helpers.
run $DB tests/sql/offers_stage_b/20_regression.sql
run $DB tests/sql/offers_stage_b/30_offer_tests.sql
echo "== tests/sql/offers_stage_b/50_concurrency.sh"
PSQLBIN="$PSQLBIN" PGPORT="$PGPORT" bash tests/sql/offers_stage_b/50_concurrency.sh $DB || exit 1

run $DB tests/sql/offers_stage_c/40_stage_c_tests.sql
echo "== tests/sql/offers_stage_c/60_concurrency.sh"
PSQLBIN="$PSQLBIN" PGPORT="$PGPORT" bash tests/sql/offers_stage_c/60_concurrency.sh $DB || exit 1
echo "ALL PASSED"
