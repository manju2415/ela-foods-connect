-- Run AFTER the Stage B migration. Every scenario recorded in t_baseline
-- (before the migration) must give the same result, order row, order items,
-- stock, wallets and coupon usage:
--   R1 master switch off (the shipped state)
--   R2 switch off, checkout sends apply_offers (a future app while still off)
--   R3 switch on, old app (no apply_offers)
--   R4 switch on + apply_offers, with a live offer on a product not in the cart
-- Only the new keys (offer_mode / offer_lines / offer_savings / offer_quote_id
-- on the result, and the always-NULL offer columns on order items) are ignored.
\set ON_ERROR_STOP 1

CREATE OR REPLACE FUNCTION public.t_norm(o jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_items jsonb;
BEGIN
  IF o->'items' IS NOT NULL AND jsonb_typeof(o->'items') = 'array' THEN
    IF EXISTS (SELECT 1 FROM jsonb_array_elements(o->'items') i
               WHERE (i ? 'offer_id' AND i->'offer_id' <> 'null') OR (i ? 'offer_item_id' AND i->'offer_item_id' <> 'null')
                  OR (i ? 'regular_price' AND i->'regular_price' <> 'null')) THEN
      RAISE EXCEPTION 'an order item was marked as an offer row: %', o->'items';
    END IF;
    SELECT jsonb_agg(i - 'offer_id' - 'offer_item_id' - 'regular_price') INTO v_items FROM jsonb_array_elements(o->'items') i;
    o := jsonb_set(o, '{items}', v_items);
  END IF;
  IF jsonb_typeof(o->'result'->'offer_lines') = 'array' AND jsonb_array_length(o->'result'->'offer_lines') > 0 THEN
    RAISE EXCEPTION 'offer lines applied where no offer should match: %', o->'result';
  END IF;
  RETURN jsonb_set(o, '{result}', (o->'result') - 'offer_mode' - 'offer_lines' - 'offer_savings' - 'offer_quote_id');
END $$;

CREATE OR REPLACE FUNCTION public.t_regress(p_label text, p_extra_ship jsonb) RETURNS void LANGUAGE plpgsql AS $$
DECLARE c record; v_now jsonb; v_n integer := 0;
BEGIN
  FOR c IN SELECT name, out FROM t_baseline ORDER BY name LOOP
    v_now := public.t_norm(public.t_run_case(c.name, p_extra_ship));
    IF v_now IS DISTINCT FROM public.t_norm(c.out) THEN
      RAISE EXCEPTION '% %: differs from before Stage B. before: % after: %', p_label, c.name, public.t_norm(c.out), v_now;
    END IF;
    v_n := v_n + 1;
  END LOOP;
  RAISE NOTICE '% ok (% scenarios identical)', p_label, v_n;
END $$;

-- R1
SELECT public.t_regress('R1 switch off', '{}');
-- R2
SELECT public.t_regress('R2 switch off + apply_offers', '{"apply_offers": true}');
-- R3 / R4: switch on, one live offer on Ghee (not in any scenario).
UPDATE platform_settings SET value = '{"enabled": true}' WHERE key = 'offers_settings';
INSERT INTO offers (id, kind, name, starts_at, ends_at, is_active, max_units_per_order)
VALUES ('3b000000-0000-0000-0000-0000000000ff', 'festival', 'Unrelated', now() - interval '1 day', now() + interval '1 day', true, 5);
INSERT INTO offer_items (offer_id, product_id, offer_price) VALUES ('3b000000-0000-0000-0000-0000000000ff', '10000000-0000-0000-0000-000000000006', 99);
SELECT public.t_regress('R3 switch on, old app', '{}');
SELECT public.t_regress('R4 switch on + apply_offers, no matching offer', '{"apply_offers": true}');
DELETE FROM offers WHERE id = '3b000000-0000-0000-0000-0000000000ff';
UPDATE platform_settings SET value = '{"enabled": false}' WHERE key = 'offers_settings';

-- R5: nothing above left rows behind (every scenario rolled back).
DO $$ BEGIN
  IF (SELECT count(*) FROM orders) <> 0 OR (SELECT count(*) FROM offer_quote_locks) <> 0 THEN
    RAISE EXCEPTION 'scenarios left rows behind';
  END IF;
  RAISE NOTICE 'R5 ok';
END $$;
