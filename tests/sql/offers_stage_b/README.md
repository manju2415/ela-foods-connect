# Offers Stage B — local Postgres tests

Runs entirely on a local Postgres 17; never connects to Supabase.

```sh
# start a throwaway cluster once (Windows paths shown)
PG="/c/Program Files/PostgreSQL/17/bin"
"$PG/initdb.exe" -D /tmp/pgb -U postgres -A trust && "$PG/pg_ctl.exe" -D /tmp/pgb -o "-p 55434" -l /tmp/pgb.log start

bash tests/sql/offers_stage_b/run.sh        # ends with "ALL PASSED"
```

What `run.sh` does, in order:

| Step | File | Checks |
|---|---|---|
| 1 | `00_stub_schema.sql` | Production-shaped tables (orders, order_items with the real insert policies, coupons, wallets, stores, inventory…) and fixtures |
| 2 | real migrations | `drizzle/…/0001` (quote_checkout, place_paid_order), `20261006` (member price), `20261101` (express), `20261103200000` (offers A) |
| 3 | `05_harness.sql`, `06_baseline.sql` | 34 checkout scenarios run **before** Stage B and recorded |
| 4 | guard | A copy with a different `quote_checkout` must refuse the migration and change nothing |
| 5 | Stage B migration, twice | Applies; the re-run is a no-op |
| 6 | `20_regression.sql` | The 34 scenarios give identical results/rows/stock/wallets/coupons with the switch off, off + `apply_offers`, on + old app, on + `apply_offers` with no matching offer |
| 7 | `30_offer_tests.sql` | B1–B41: ₹9 unlock, festival, deal, overlap, variants, audience, member/registration pricing, coupons, free delivery, limits, cap, reservations, stock, Razorpay snapshot, offer changing/ending/deleted mid-payment, retries, duplicate and double payments, tampering, pickup, express, wallet, preview, access |
| 8 | `50_concurrency.sh` | Two real sessions racing for the last unit (quotes; wallet orders) and a deadlock check |

Rollback check (manual): after a run, apply `otp_diagnostics/60_PROPOSED_offers_stage_b_rollback.sql`
to the test database; `place_order_atomic` / `quote_checkout` hashes return to
`97e95eac…` / `03e34cca…` and `SELECT t_regress('after rollback', '{}')` passes.
