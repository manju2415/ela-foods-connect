-- Harness: runs one checkout in a rolled-back subtransaction and returns
-- everything it changed, so the same scenario can be compared before and
-- after the Stage B migration.
\set ON_ERROR_STOP 1

-- p: {uid, role ('authenticated' | 'service_role'), via ('poa' | 'quote' | 'paid'),
--     items, ship, fulfil, store, coupon, wallet, key, captured, payment_id, setup}
CREATE OR REPLACE FUNCTION public.t_run(p jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r jsonb; v_out jsonb; v_oid uuid;
BEGIN
  BEGIN
    IF p ? 'setup' THEN EXECUTE p->>'setup'; END IF;
    PERFORM set_config('test.uid', COALESCE(p->>'jwt_uid', p->>'uid', ''), true);
    PERFORM set_config('request.jwt.claims', json_build_object('role', COALESCE(p->>'role', 'authenticated'))::text, true);
    IF COALESCE(p->>'via', 'poa') = 'quote' THEN
      r := public.quote_checkout((p->>'uid')::uuid, p->'items', COALESCE(p->'ship', '{}'::jsonb), COALESCE(p->>'fulfil', 'delivery'),
             NULLIF(p->>'store', '')::uuid, NULLIF(p->>'coupon', ''), COALESCE((p->>'wallet')::boolean, false), NULL, NULL);
    ELSIF p->>'via' = 'paid' THEN
      r := public.place_paid_order(p->>'payment_id', (p->>'captured')::numeric, (p->>'uid')::uuid,
             jsonb_build_object('items', p->'items', 'shipping_address', COALESCE(p->'ship', '{}'::jsonb),
                                'fulfillment_type', COALESCE(p->>'fulfil', 'delivery'), 'pickup_store_id', p->>'store',
                                'coupon_code', p->>'coupon', 'use_wallet', COALESCE((p->>'wallet')::boolean, false)));
    ELSE
      r := public.place_order_atomic((p->>'uid')::uuid, p->'items', COALESCE(p->'ship', '{}'::jsonb), COALESCE(p->>'fulfil', 'delivery'),
             NULLIF(p->>'store', '')::uuid, NULLIF(p->>'coupon', ''), COALESCE((p->>'wallet')::boolean, false), 'online', NULL, NULL, p->>'key');
    END IF;
    v_oid := NULLIF(r->>'order_id', '')::uuid;
    v_out := jsonb_build_object(
      'result', r - 'order_id' - 'order_number',
      'order', (SELECT to_jsonb(o) - 'id' - 'order_number' - 'created_at' FROM orders o WHERE o.id = v_oid),
      'items', (SELECT jsonb_agg(to_jsonb(i) - 'id' - 'order_id' - 'created_at' ORDER BY i.product_name, i.product_price, i.quantity)
                FROM order_items i WHERE i.order_id = v_oid),
      'stock', (SELECT jsonb_object_agg(id, stock_quantity) FROM products),
      'vstock', (SELECT jsonb_object_agg(id, stock_quantity) FROM product_variants),
      'sstock', (SELECT jsonb_object_agg(product_id, stock_quantity) FROM store_inventory),
      'wallets', (SELECT jsonb_object_agg(user_id, jsonb_build_array(balance, purchase_only_balance, withdrawable_balance)) FROM wallets),
      'coupons', (SELECT jsonb_object_agg(code, usage_count) FROM coupons),
      'orders_count', (SELECT count(*) FROM orders));
    RAISE EXCEPTION 'T_ROLLBACK';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM <> 'T_ROLLBACK' THEN RAISE; END IF;
  END;
  RETURN v_out;
END $$;

-- Scenario matrix for the regression check (no offers involved).
CREATE TABLE public.t_cases (name text PRIMARY KEY, p jsonb NOT NULL);
INSERT INTO t_cases VALUES
 ('nonmember_below_free',  '{"uid":"00000000-0000-0000-0000-0000000000c1","items":[{"product_id":"10000000-0000-0000-0000-000000000001","quantity":1}],"ship":{"address_line1":"1 MG Road"}}'),
 ('member_above_free',     '{"uid":"00000000-0000-0000-0000-0000000000c2","items":[{"product_id":"10000000-0000-0000-0000-000000000001","quantity":2}],"ship":{"address_line1":"1 MG Road"}}'),
 ('founding_member',       '{"uid":"00000000-0000-0000-0000-0000000000c5","items":[{"product_id":"10000000-0000-0000-0000-000000000002","quantity":3}],"ship":{"address_line1":"1 MG Road"}}'),
 ('variants',              '{"uid":"00000000-0000-0000-0000-0000000000c1","items":[{"product_id":"10000000-0000-0000-0000-000000000004","variant_id":"20000000-0000-0000-0000-000000000001","quantity":2},{"product_id":"10000000-0000-0000-0000-000000000004","variant_id":"20000000-0000-0000-0000-000000000002","quantity":1}],"ship":{"address_line1":"1 MG Road"}}'),
 ('coupon_pct',            '{"uid":"00000000-0000-0000-0000-0000000000c1","coupon":"PCT10","items":[{"product_id":"10000000-0000-0000-0000-000000000001","quantity":1},{"product_id":"10000000-0000-0000-0000-000000000003","quantity":1}],"ship":{"address_line1":"1 MG Road"}}'),
 ('coupon_flat',           '{"uid":"00000000-0000-0000-0000-0000000000c1","coupon":"FLAT50","items":[{"product_id":"10000000-0000-0000-0000-000000000001","quantity":1}],"ship":{"address_line1":"1 MG Road"}}'),
 ('coupon_flat_capped',    '{"uid":"00000000-0000-0000-0000-0000000000c1","coupon":"FLAT999","items":[{"product_id":"10000000-0000-0000-0000-000000000002","quantity":1}],"ship":{"address_line1":"1 MG Road"}}'),
 ('coupon_below_min',      '{"uid":"00000000-0000-0000-0000-0000000000c1","coupon":"FLAT50","items":[{"product_id":"10000000-0000-0000-0000-000000000003","quantity":1}],"ship":{"address_line1":"1 MG Road"}}'),
 ('coupon_members_nonmem', '{"uid":"00000000-0000-0000-0000-0000000000c1","coupon":"MEMB","items":[{"product_id":"10000000-0000-0000-0000-000000000001","quantity":1}],"ship":{"address_line1":"1 MG Road"}}'),
 ('coupon_members_member', '{"uid":"00000000-0000-0000-0000-0000000000c2","coupon":"memb","items":[{"product_id":"10000000-0000-0000-0000-000000000001","quantity":1}],"ship":{"address_line1":"1 MG Road"}}'),
 ('coupon_first',          '{"uid":"00000000-0000-0000-0000-0000000000c1","coupon":"FIRST","items":[{"product_id":"10000000-0000-0000-0000-000000000001","quantity":1}],"ship":{"address_line1":"1 MG Road"}}'),
 ('wallet_partial',        '{"uid":"00000000-0000-0000-0000-0000000000c3","wallet":true,"items":[{"product_id":"10000000-0000-0000-0000-000000000001","quantity":1}],"ship":{"address_line1":"1 MG Road"}}'),
 ('wallet_full',           '{"uid":"00000000-0000-0000-0000-0000000000c4","wallet":true,"items":[{"product_id":"10000000-0000-0000-0000-000000000001","quantity":1}],"ship":{"address_line1":"1 MG Road"}}'),
 ('pickup_store_stock',    '{"uid":"00000000-0000-0000-0000-0000000000c1","fulfil":"store_pickup","store":"50000000-0000-0000-0000-000000000001","items":[{"product_id":"10000000-0000-0000-0000-000000000001","quantity":2}]}'),
 ('pickup_central',        '{"uid":"00000000-0000-0000-0000-0000000000c1","fulfil":"store_pickup","store":"50000000-0000-0000-0000-000000000001","items":[{"product_id":"10000000-0000-0000-0000-000000000003","quantity":2}]}'),
 ('pickup_store_short',    '{"uid":"00000000-0000-0000-0000-0000000000c1","fulfil":"store_pickup","store":"50000000-0000-0000-0000-000000000001","items":[{"product_id":"10000000-0000-0000-0000-000000000001","quantity":6}]}'),
 ('express',               '{"uid":"00000000-0000-0000-0000-0000000000c1","items":[{"product_id":"10000000-0000-0000-0000-000000000001","quantity":1}],"ship":{"address_line1":"1 MG Road","delivery_type":"express","latitude":12.97,"longitude":77.59}}'),
 ('express_far',           '{"uid":"00000000-0000-0000-0000-0000000000c1","items":[{"product_id":"10000000-0000-0000-0000-000000000001","quantity":1}],"ship":{"address_line1":"1 MG Road","delivery_type":"express","latitude":13.5,"longitude":77.59}}'),
 ('registration_off',      '{"uid":"00000000-0000-0000-0000-0000000000c1","setup":"INSERT INTO platform_settings(key,value) VALUES (''registration_settings'',''{\"registration_enabled\": false}'')","items":[{"product_id":"10000000-0000-0000-0000-000000000001","quantity":1}],"ship":{"address_line1":"1 MG Road"}}'),
 ('free_shipping_off',     '{"uid":"00000000-0000-0000-0000-0000000000c2","setup":"UPDATE platform_settings SET value = value || ''{\"enable_free_shipping\": false}'' WHERE key=''shipping_settings''","items":[{"product_id":"10000000-0000-0000-0000-000000000001","quantity":2}],"ship":{"address_line1":"1 MG Road"}}'),
 ('out_of_stock',          '{"uid":"00000000-0000-0000-0000-0000000000c1","items":[{"product_id":"10000000-0000-0000-0000-000000000005","quantity":2}],"ship":{"address_line1":"1 MG Road"}}'),
 ('inactive_product',      '{"uid":"00000000-0000-0000-0000-0000000000c1","setup":"UPDATE products SET is_active=false WHERE id=''10000000-0000-0000-0000-000000000007''","items":[{"product_id":"10000000-0000-0000-0000-000000000007","quantity":1}],"ship":{"address_line1":"1 MG Road"}}'),
 ('client_price_ignored',  '{"uid":"00000000-0000-0000-0000-0000000000c1","items":[{"product_id":"10000000-0000-0000-0000-000000000001","quantity":1,"price":1,"offer_price":1,"unit_price":1}],"ship":{"address_line1":"1 MG Road"}}'),
 ('no_address',            '{"uid":"00000000-0000-0000-0000-0000000000c1","items":[{"product_id":"10000000-0000-0000-0000-000000000001","quantity":1}],"ship":{}}'),
 ('wrong_user',            '{"uid":"00000000-0000-0000-0000-0000000000c2","items":[{"product_id":"10000000-0000-0000-0000-000000000001","quantity":1}],"ship":{"address_line1":"1 MG Road"}}'),
 ('idempotent_replay',     '{"uid":"00000000-0000-0000-0000-0000000000c1","key":"k-1","setup":"INSERT INTO orders(user_id,order_number,total_amount,idempotency_key) VALUES (''00000000-0000-0000-0000-0000000000c1'',''OLD1'',123,''k-1'')","items":[{"product_id":"10000000-0000-0000-0000-000000000001","quantity":1}],"ship":{"address_line1":"1 MG Road"}}'),
 ('quote_basic',           '{"via":"quote","role":"service_role","uid":"00000000-0000-0000-0000-0000000000c1","coupon":"PCT10","items":[{"product_id":"10000000-0000-0000-0000-000000000001","quantity":1},{"product_id":"10000000-0000-0000-0000-000000000002","quantity":2}],"ship":{"address_line1":"1 MG Road"}}'),
 ('quote_wallet',          '{"via":"quote","role":"service_role","uid":"00000000-0000-0000-0000-0000000000c3","wallet":true,"items":[{"product_id":"10000000-0000-0000-0000-000000000001","quantity":1}],"ship":{"address_line1":"1 MG Road"}}'),
 ('quote_express',         '{"via":"quote","role":"service_role","uid":"00000000-0000-0000-0000-0000000000c1","items":[{"product_id":"10000000-0000-0000-0000-000000000001","quantity":1}],"ship":{"address_line1":"1 MG Road","delivery_type":"express","latitude":12.97,"longitude":77.59}}'),
 ('paid_exact',            '{"via":"paid","role":"service_role","payment_id":"pay_A","captured":350,"uid":"00000000-0000-0000-0000-0000000000c1","items":[{"product_id":"10000000-0000-0000-0000-000000000001","quantity":1}],"ship":{"address_line1":"1 MG Road"}}'),
 ('paid_under',            '{"via":"paid","role":"service_role","payment_id":"pay_B","captured":349,"uid":"00000000-0000-0000-0000-0000000000c1","items":[{"product_id":"10000000-0000-0000-0000-000000000001","quantity":1}],"ship":{"address_line1":"1 MG Road"}}'),
 ('paid_over',             '{"via":"paid","role":"service_role","payment_id":"pay_C","captured":400,"uid":"00000000-0000-0000-0000-0000000000c1","items":[{"product_id":"10000000-0000-0000-0000-000000000001","quantity":1}],"ship":{"address_line1":"1 MG Road"}}'),
 ('paid_express',          '{"via":"paid","role":"service_role","payment_id":"pay_D","captured":399,"uid":"00000000-0000-0000-0000-0000000000c1","items":[{"product_id":"10000000-0000-0000-0000-000000000001","quantity":1}],"ship":{"address_line1":"1 MG Road","delivery_type":"express","latitude":13.5,"longitude":77.59}}'),
 ('paid_replay',           '{"via":"paid","role":"service_role","payment_id":"pay_E","captured":350,"setup":"INSERT INTO orders(user_id,order_number,total_amount,idempotency_key) VALUES (''00000000-0000-0000-0000-0000000000c1'',''OLD2'',350,''rzp:pay_E'')","uid":"00000000-0000-0000-0000-0000000000c1","items":[{"product_id":"10000000-0000-0000-0000-000000000001","quantity":1}],"ship":{"address_line1":"1 MG Road"}}');

-- 'wrong_user': the JWT belongs to c1 but the order is for c2.
UPDATE t_cases SET p = p || '{"jwt_uid":"00000000-0000-0000-0000-0000000000c1"}' WHERE name = 'wrong_user';
CREATE OR REPLACE FUNCTION public.t_run_case(p_name text, p_extra_ship jsonb DEFAULT '{}'::jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE p jsonb;
BEGIN
  SELECT c.p INTO p FROM t_cases c WHERE c.name = p_name;
  IF p_extra_ship <> '{}'::jsonb THEN
    p := p || jsonb_build_object('ship', COALESCE(p->'ship', '{}'::jsonb) || p_extra_ship);
  END IF;
  RETURN public.t_run(p);
END $$;
