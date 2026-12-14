#!/usr/bin/env bash
# Stage C: two real sessions for the SAME customer, each taking a ₹9 item from
# a DIFFERENT ₹9 offer at the same moment (different offer rows, so only the
# per-customer lock keeps them apart). At most one ₹9 unit may be sold today.
# Called by run.sh after 40_stage_c_tests.sql (uses its t_* helpers).
set -uo pipefail
DB="$1"; shift
psqlq() { "$PSQLBIN" -p "$PGPORT" -U postgres -X -q -At -v ON_ERROR_STOP=1 -d "$DB" "$@"; }
fail() { echo "FAILED: $*"; exit 1; }
A_OUT=$(mktemp); B_OUT=$(mktemp)

setup() {
  psqlq -c "SELECT t_reset();" -c "SELECT t_second_promo(1, NULL);" >/dev/null || fail "setup"
}

# C5: wallet-only orders (priced live, committed), same customer, two ₹9 offers,
# no product in common (so only the customer lock can make B wait).
setup
psqlq -c "BEGIN" -c "SELECT t_order('c4', jsonb_build_array(t_i('rice', 1), t_i('salt', 1)), '{}', true)->>'success'" \
      -c "SELECT pg_sleep(3)" -c "COMMIT" >"$A_OUT" 2>&1 &
A_PID=$!
sleep 1
START=$(date +%s)
psqlq -c "SELECT t_order('c4', jsonb_build_array(t_i('ghee', 1), t_i('tea', 1)), '{}', true)->>'success'" >"$B_OUT" 2>&1 || fail "C5 session B: $(cat "$B_OUT")"
WAITED=$(( $(date +%s) - START ))
wait $A_PID || fail "C5 session A: $(cat "$A_OUT")"
grep -q '^true' "$A_OUT" || fail "C5 A failed: $(cat "$A_OUT")"
grep -q '^true' "$B_OUT" || fail "C5 B failed: $(cat "$B_OUT")"
PROMO=$(psqlq -c "SELECT offers_promo_units_today(t_uid('c4'))")
TEA=$(psqlq -c "SELECT trim_scale(product_price) FROM order_items WHERE product_name = 'Tea'")
[ "$PROMO" = "1" ] || fail "C5 ₹9 units today should be 1, got $PROMO"
[ "$TEA" = "120" ] || fail "C5 tea should be the normal price 120, got $TEA"
[ "$WAITED" -ge 1 ] || fail "C5 B did not wait for A (waited ${WAITED}s)"
echo "C5 ok (same customer, two ₹9 offers in parallel: one ₹9 unit; B waited ${WAITED}s, tea at ₹$TEA)"

# C6: different customers are not serialised by the customer lock (no shared
# products either, so no product-row lock is involved).
setup
psqlq -c "INSERT INTO wallets (user_id, balance, purchase_only_balance) VALUES (t_uid('c6'), 1000, 1000) ON CONFLICT (user_id) DO UPDATE SET balance = 1000, purchase_only_balance = 1000, withdrawable_balance = 0;" >/dev/null || fail "C6 setup"
psqlq -c "BEGIN" -c "SELECT t_order('c4', jsonb_build_array(t_i('rice', 1), t_i('salt', 1)), '{}', true)->>'success'" \
      -c "SELECT pg_sleep(3)" -c "COMMIT" >"$A_OUT" 2>&1 &
A_PID=$!
sleep 1
START=$(date +%s)
psqlq -c "SELECT t_order('c6', jsonb_build_array(t_i('ghee', 1), t_i('tea', 1)), '{}', true)->>'success'" >"$B_OUT" 2>&1 || fail "C6 session B: $(cat "$B_OUT")"
WAITED=$(( $(date +%s) - START ))
wait $A_PID || fail "C6 session A: $(cat "$A_OUT")"
[ "$WAITED" -lt 2 ] || fail "C6 another customer waited ${WAITED}s"
[ "$(psqlq -c "SELECT offers_promo_units_today(t_uid('c6'))")" = "1" ] || fail "C6 c6 should get its own ₹9 unit"
echo "C6 ok (another customer is not held up: waited ${WAITED}s, got its own ₹9 unit)"

psqlq -c "SELECT t_reset();" -c "DELETE FROM offer_items; DELETE FROM offers; DELETE FROM orders; DELETE FROM offer_quote_locks;" \
      -c "UPDATE platform_settings SET value = '{\"enabled\": false}' WHERE key = 'offers_settings';" >/dev/null
rm -f "$A_OUT" "$B_OUT"
