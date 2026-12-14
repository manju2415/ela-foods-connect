#!/usr/bin/env bash
# Two real sessions racing for the last unit of an offer (cap 1).
# Called by run.sh after 30_offer_tests.sql (uses its t_* helpers).
set -uo pipefail
DB="$1"; shift
psqlq() { "$PSQLBIN" -p "$PGPORT" -U postgres -X -q -At -v ON_ERROR_STOP=1 -d "$DB" "$@"; }
fail() { echo "FAILED: $*"; exit 1; }

setup() {
  psqlq -c "SELECT t_reset();" \
        -c "SELECT t_add_offer('f9', 'festival', 'oil', 150, 1, NULL, 1);" \
        -c "INSERT INTO wallets (user_id, balance, purchase_only_balance) VALUES (t_uid('c6'), 1000, 1000), (t_uid('c7'), 1000, 1000) ON CONFLICT (user_id) DO UPDATE SET balance = 1000, purchase_only_balance = 1000, withdrawable_balance = 0;" >/dev/null \
    || fail "setup"
}

# C1: two Razorpay quotes at the same moment. A holds its transaction open for
# 3 s after quoting; B must wait for A's snapshot and then not get the unit.
setup
A_OUT=$(mktemp); B_OUT=$(mktemp)
psqlq -c "BEGIN" -c "SELECT trim_scale((t_quote('c1', jsonb_build_array(t_i('oil', 1)))->>'total_amount')::numeric)" -c "SELECT pg_sleep(3)" -c "COMMIT" >"$A_OUT" 2>&1 &
A_PID=$!
sleep 1
START=$(date +%s)
psqlq -c "SELECT trim_scale((t_quote('c6', jsonb_build_array(t_i('oil', 1)))->>'total_amount')::numeric)" >"$B_OUT" 2>&1 || fail "C1 session B: $(cat "$B_OUT")"
WAITED=$(( $(date +%s) - START ))
wait $A_PID || fail "C1 session A: $(cat "$A_OUT")"
A=$(grep -E '^[0-9]' "$A_OUT" | head -1); B=$(grep -E '^[0-9]' "$B_OUT" | head -1)
[ "$A" = "200" ] || fail "C1 A should get the offer (150 + 50), got '$A'"
[ "$B" = "250" ] || fail "C1 B should pay the normal price (200 + 50), got '$B'"
[ "$WAITED" -ge 1 ] || fail "C1 B did not wait for A (waited ${WAITED}s)"
echo "C1 ok (parallel quotes: A got the last unit, B waited ${WAITED}s and paid the normal price)"

# C2: two wallet-only orders at the same moment (priced live, committed).
setup
psqlq -c "BEGIN" -c "SELECT t_order('c6', jsonb_build_array(t_i('oil', 1)), '{}', true)->>'success'" -c "SELECT pg_sleep(3)" -c "COMMIT" >"$A_OUT" 2>&1 &
A_PID=$!
sleep 1
psqlq -c "SELECT t_order('c7', jsonb_build_array(t_i('oil', 1)), '{}', true)->>'success'" >"$B_OUT" 2>&1 || fail "C2 session B: $(cat "$B_OUT")"
wait $A_PID || fail "C2 session A: $(cat "$A_OUT")"
SOLD=$(psqlq -c "SELECT offers_units_used('3b000000-0000-0000-0000-0000000000f9')")
PRICES=$(psqlq -c "SELECT string_agg(trim_scale(oi.product_price)::text, ',' ORDER BY o.user_id) FROM order_items oi JOIN orders o ON o.id = oi.order_id WHERE oi.product_name = 'Oil 1L'")
[ "$SOLD" = "1" ] || fail "C2 offer units sold should be 1 (cap), got $SOLD"
[ "$PRICES" = "150,200" ] || fail "C2 prices should be 150 (first) and 200 (second), got $PRICES"
echo "C2 ok (parallel wallet orders: cap 1 never exceeded, prices $PRICES)"

# C3: a quote with offers and an ordinary order on the same product at the
# same time: no deadlock (offer rows are always locked before product rows).
setup
psqlq -c "BEGIN" -c "SELECT set_config('test.uid', t_uid('c7')::text, true), set_config('request.jwt.claims', '{\"role\":\"authenticated\"}', true)" \
      -c "SELECT place_order_atomic(t_uid('c7'), jsonb_build_array(t_i('oil', 1), t_i('rice', 1)), '{\"address_line1\":\"x\"}', 'delivery', NULL, NULL, true, 'online', NULL, NULL, NULL)->>'success'" \
      -c "SELECT pg_sleep(2)" -c "COMMIT" >"$A_OUT" 2>&1 &
A_PID=$!
sleep 0.5
psqlq -c "SELECT t_quote('c1', jsonb_build_array(t_i('rice', 1), t_i('oil', 1)))->>'success'" >"$B_OUT" 2>&1 || fail "C3 session B: $(cat "$B_OUT")"
wait $A_PID || fail "C3 session A: $(cat "$A_OUT")"
grep -q '^true' "$B_OUT" || fail "C3 quote failed: $(cat "$B_OUT")"
echo "C3 ok (offer quote + ordinary order on the same products: no deadlock)"

# C4: two payments at the same moment for the last unit, both quoted while
# the unit was free (A's hold had expired when B quoted; both holds have now
# expired). Exactly one order gets the offer; the other payment is refused
# (-> needs_refund), so the cap is never exceeded and nobody is overcharged.
setup
psqlq -c "CREATE TABLE IF NOT EXISTS t_q (name text PRIMARY KEY, q jsonb); TRUNCATE t_q;" \
      -c "INSERT INTO t_q SELECT 'a', t_quote('c1', jsonb_build_array(t_i('oil', 1)));" \
      -c "UPDATE offer_quote_locks SET reserve_until = now() - interval '1 second';" \
      -c "INSERT INTO t_q SELECT 'b', t_quote('c6', jsonb_build_array(t_i('oil', 1)));" \
      -c "UPDATE offer_quote_locks SET reserve_until = now() - interval '1 second';" >/dev/null || fail "C4 setup"
[ "$(psqlq -c "SELECT string_agg(trim_scale((q->>'total_amount')::numeric)::text, ',' ORDER BY name) FROM t_q")" = "200,200" ] || fail "C4 both quotes should include the offer"
PAY="SELECT t_paid('pay_c4_%s', 200, '%s', t_payload(jsonb_build_array(t_i('oil', 1)), (SELECT q FROM t_q WHERE name = '%s')))->>'success'"
psqlq -c "BEGIN" -c "$(printf "$PAY" a c1 a)" -c "SELECT pg_sleep(3)" -c "COMMIT" >"$A_OUT" 2>&1 &
A_PID=$!
sleep 1
psqlq -c "$(printf "$PAY" b c6 b)" >"$B_OUT" 2>&1 || fail "C4 session B: $(cat "$B_OUT")"
wait $A_PID || fail "C4 session A: $(cat "$A_OUT")"
A=$(grep -E '^(true|false)' "$A_OUT" | head -1); B=$(grep -E '^(true|false)' "$B_OUT" | head -1)
SOLD=$(psqlq -c "SELECT offers_units_used('3b000000-0000-0000-0000-0000000000f9')")
[ "$A" = "true" ] || fail "C4 first payment should succeed, got '$A'"
[ "$B" = "false" ] || fail "C4 second payment should be refused, got '$B'"
[ "$SOLD" = "1" ] || fail "C4 cap 1 exceeded: $SOLD sold"
echo "C4 ok (parallel payments for the last unit: one order, the other refused for refund, cap kept)"
psqlq -c "DROP TABLE t_q" >/dev/null

psqlq -c "SELECT t_reset(); DELETE FROM offer_items; DELETE FROM offers; DELETE FROM orders; DELETE FROM offer_quote_locks; DELETE FROM wallets WHERE user_id IN (t_uid('c6'), t_uid('c7')); UPDATE platform_settings SET value = '{\"enabled\": false}' WHERE key = 'offers_settings';" >/dev/null
rm -f "$A_OUT" "$B_OUT"
