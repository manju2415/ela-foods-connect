#!/usr/bin/env bash
# Offers Stage B: local Postgres test run (never touches Supabase).
#   bash tests/sql/offers_stage_b/run.sh            # PG 17 at the default Windows path, port 55434
#   PGBIN=/usr/lib/postgresql/17/bin PGPORT=5544 bash tests/sql/offers_stage_b/run.sh
set -uo pipefail
cd "$(dirname "$0")/../../.."
PGBIN="${PGBIN:-/c/Program Files/PostgreSQL/17/bin}"
PGPORT="${PGPORT:-55434}"
DB=offers_stage_b_test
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
# The real checkout functions, in the order production got them.
run $DB drizzle/migrations/0001_payment_first_member_checkout.sql
run $DB supabase/migrations/20261006000000_member_price_when_registration_off.sql
run $DB supabase/migrations/20261101000000_express_delivery.sql
run $DB supabase/migrations/20261103200000_offers_stage_a.sql
run $DB tests/sql/offers_stage_b/05_harness.sql
run $DB tests/sql/offers_stage_b/06_baseline.sql

# Guard: a copy whose live quote_checkout differs must refuse the migration untouched.
psqlq -d postgres -c "CREATE DATABASE ${DB}_guard TEMPLATE $DB" || exit 1
psqlq -d ${DB}_guard -c "CREATE OR REPLACE FUNCTION public.quote_checkout(p_user_id uuid, p_items jsonb, p_shipping_address jsonb, p_fulfillment_type text DEFAULT 'delivery', p_pickup_store_id uuid DEFAULT NULL, p_coupon_code text DEFAULT NULL, p_use_wallet boolean DEFAULT false, p_preferred_delivery_date date DEFAULT NULL, p_preferred_delivery_slot_id uuid DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS \$\$ SELECT '{}'::jsonb \$\$" || exit 1
echo "== guard: modified quote_checkout"
if out=$(psqlq -d ${DB}_guard -f supabase/migrations/20261104100000_offers_stage_b_pricing.sql 2>&1); then
  echo "FAILED: migration ran over a modified quote_checkout"; exit 1
fi
printf '%s\n' "$out" | grep -q "quote_checkout differs" || { echo "FAILED: unexpected guard output: $out"; exit 1; }
[ "$(psqlq -d ${DB}_guard -Atc "select count(*) from pg_proc where proname = 'offers_allocate'")" = "0" ] || { echo "FAILED: guard left objects behind"; exit 1; }
[ "$(psqlq -d ${DB}_guard -Atc "select count(*) from information_schema.columns where table_name = 'order_items' and column_name = 'offer_id'")" = "0" ] || { echo "FAILED: guard left columns behind"; exit 1; }
echo "guard ok (refused, nothing changed)"
psqlq -d postgres -c "DROP DATABASE ${DB}_guard"

run $DB supabase/migrations/20261104100000_offers_stage_b_pricing.sql
echo "== re-run of the Stage B migration (must succeed and change nothing)"
run $DB supabase/migrations/20261104100000_offers_stage_b_pricing.sql
run $DB tests/sql/offers_stage_b/20_regression.sql
run $DB tests/sql/offers_stage_b/30_offer_tests.sql
echo "== tests/sql/offers_stage_b/50_concurrency.sh"
PSQLBIN="$PSQLBIN" PGPORT="$PGPORT" bash tests/sql/offers_stage_b/50_concurrency.sh $DB || exit 1
echo "ALL PASSED"
