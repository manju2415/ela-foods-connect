-- Offers Stage B behaviour tests. Run after 20_regression.sql.
-- Each block prints "Bn ok" or stops with an error.
\set ON_ERROR_STOP 1

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.t_eq(p_label text, p_got anyelement, p_want anyelement) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION '%: got %, want %', p_label, p_got, p_want;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION public.expect_error(p_sql text, p_pattern text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE p_sql;
  EXCEPTION WHEN others THEN
    IF SQLERRM !~* p_pattern THEN
      RAISE EXCEPTION 'expected error like "%", got "%" for: %', p_pattern, SQLERRM, p_sql;
    END IF;
    RETURN;
  END;
  RAISE EXCEPTION 'expected an error like "%" but it succeeded: %', p_pattern, p_sql;
END $$;

-- One cart line by product slug (and variant label).
CREATE OR REPLACE FUNCTION public.t_i(p_slug text, p_qty integer, p_variant text DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('product_id', p.id, 'variant_id', v.id, 'quantity', p_qty)
  FROM products p LEFT JOIN product_variants v ON v.product_id = p.id AND v.label = p_variant
  WHERE p.slug = p_slug;
$$;

CREATE OR REPLACE FUNCTION public.t_uid(p_n text) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$
  SELECT ('00000000-0000-0000-0000-0000000000' || p_n)::uuid;
$$;

-- Price a cart as a signed-in customer, rolled back. Ship defaults to a home
-- address with apply_offers = true.
CREATE OR REPLACE FUNCTION public.t_price(p_user text, p_items jsonb, p_coupon text DEFAULT NULL, p_ship jsonb DEFAULT '{}'::jsonb,
                                          p_wallet boolean DEFAULT false, p_fulfil text DEFAULT 'delivery') RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.t_run(jsonb_build_object(
    'uid', public.t_uid(p_user), 'items', p_items, 'coupon', p_coupon, 'wallet', p_wallet, 'fulfil', p_fulfil,
    'store', CASE WHEN p_fulfil = 'store_pickup' THEN '50000000-0000-0000-0000-000000000001' END,
    'ship', '{"address_line1": "1 MG Road", "apply_offers": true}'::jsonb || p_ship));
$$;

-- "Salt 1kg 9x1 | Salt 1kg 30x2" from a t_run result.
CREATE OR REPLACE FUNCTION public.t_rows(o jsonb) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(format('%s %sx%s%s', i->>'product_name', trim_scale((i->>'product_price')::numeric), i->>'quantity',
                           CASE WHEN i->>'offer_id' IS NOT NULL THEN '*' ELSE '' END), ' | '
                    ORDER BY i->>'product_name', (i->>'product_price')::numeric)
  FROM jsonb_array_elements(o->'items') i;
$$;
CREATE OR REPLACE FUNCTION public.t_total(o jsonb) RETURNS numeric LANGUAGE sql AS $$
  SELECT trim_scale((o->'result'->>'total_amount')::numeric);
$$;

CREATE OR REPLACE FUNCTION public.t_as(p_user text, p_role text) RETURNS void LANGUAGE sql AS $$
  SELECT set_config('test.uid', public.t_uid(p_user)::text, true),
         set_config('request.jwt.claims', json_build_object('role', p_role)::text, true), NULL::void;
$$;

-- Committed checkouts (not rolled back).
CREATE OR REPLACE FUNCTION public.t_order(p_user text, p_items jsonb, p_ship jsonb DEFAULT '{}'::jsonb, p_wallet boolean DEFAULT false) RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.t_as(p_user, 'authenticated');
  RETURN public.place_order_atomic(public.t_uid(p_user), p_items, '{"address_line1": "1 MG Road", "apply_offers": true}'::jsonb || p_ship,
                                   'delivery', NULL, NULL, p_wallet, 'online', NULL, NULL, NULL);
END $$;
CREATE OR REPLACE FUNCTION public.t_quote(p_user text, p_items jsonb, p_coupon text DEFAULT NULL, p_wallet boolean DEFAULT false) RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.t_as(p_user, 'service_role');
  RETURN public.quote_checkout(public.t_uid(p_user), p_items, '{"address_line1": "1 MG Road", "apply_offers": true}'::jsonb,
                               'delivery', NULL, p_coupon, p_wallet, NULL, NULL);
END $$;
-- What razorpay-create-order stores and settlePayment hands to place_paid_order.
CREATE OR REPLACE FUNCTION public.t_payload(p_items jsonb, p_quote jsonb, p_coupon text DEFAULT NULL, p_wallet boolean DEFAULT false) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('items', p_items,
    'shipping_address', '{"address_line1": "1 MG Road", "apply_offers": true}'::jsonb
                        || CASE WHEN p_quote ? 'offer_quote_id' THEN jsonb_build_object('offer_quote_id', p_quote->'offer_quote_id') ELSE '{}'::jsonb END,
    'fulfillment_type', 'delivery', 'coupon_code', p_coupon, 'use_wallet', p_wallet);
$$;
CREATE OR REPLACE FUNCTION public.t_paid(p_payment text, p_captured numeric, p_user text, p_payload jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.t_as(p_user, 'service_role');
  RETURN public.place_paid_order(p_payment, p_captured, public.t_uid(p_user), p_payload);
END $$;

CREATE OR REPLACE FUNCTION public.t_reset() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  DELETE FROM offer_quote_locks; DELETE FROM order_items; DELETE FROM orders;
  DELETE FROM offer_items; DELETE FROM offers;
  UPDATE products SET stock_quantity = CASE slug WHEN 'saffron' THEN 1 WHEN 'atta' THEN 0 ELSE 50 END, is_active = true;
  UPDATE product_variants SET stock_quantity = 50, is_active = true;
  UPDATE store_inventory SET stock_quantity = 5;
  UPDATE wallets SET balance = 100, purchase_only_balance = 60, withdrawable_balance = 40 WHERE user_id = public.t_uid('c3');
  UPDATE wallets SET balance = 1000, purchase_only_balance = 1000, withdrawable_balance = 0 WHERE user_id = public.t_uid('c4');
  DELETE FROM platform_settings WHERE key = 'registration_settings';
  UPDATE platform_settings SET value = '{"enabled": true}' WHERE key = 'offers_settings';
  -- ₹9 deals: unlock at ₹250, 1 per order, 1 per customer per day.
  INSERT INTO offers (id, kind, name, starts_at, is_active, min_cart_value, max_units_per_order, max_units_per_customer, customer_limit_period)
  VALUES ('3b000000-0000-0000-0000-000000000009', 'cart_unlock', 'Rs 9 deals', now() - interval '1 day', true, 250, 1, 1, 'day');
  INSERT INTO offer_items (id, offer_id, product_id, offer_price) VALUES
    ('3c000000-0000-0000-0000-000000000091', '3b000000-0000-0000-0000-000000000009', (SELECT id FROM products WHERE slug = 'salt'), 9),
    ('3c000000-0000-0000-0000-000000000092', '3b000000-0000-0000-0000-000000000009', (SELECT id FROM products WHERE slug = 'tea'), 9);
END $$;

CREATE OR REPLACE FUNCTION public.t_add_offer(p_id text, p_kind text, p_slug text, p_price numeric, p_per_order integer,
                                              p_variant text DEFAULT NULL, p_cap integer DEFAULT NULL, p_audience text DEFAULT 'all',
                                              p_per_customer integer DEFAULT NULL) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE v_id uuid := ('3b000000-0000-0000-0000-0000000000' || p_id)::uuid;
BEGIN
  INSERT INTO offers (id, kind, name, starts_at, ends_at, is_active, max_units_per_order, total_units_cap, audience, max_units_per_customer)
  VALUES (v_id, p_kind, 'Offer ' || p_id, now() - interval '1 hour', now() + interval '1 day', true, p_per_order, p_cap, p_audience, p_per_customer)
  ON CONFLICT (id) DO NOTHING;
  INSERT INTO offer_items (offer_id, product_id, variant_id, offer_price)
  SELECT v_id, p.id, v.id, p_price FROM products p LEFT JOIN product_variants v ON v.product_id = p.id AND v.label = p_variant
  WHERE p.slug = p_slug;
  RETURN v_id;
END $$;

-- ---------------------------------------------------------------------------
-- ₹9 unlock
-- ---------------------------------------------------------------------------
DO $$ DECLARE o jsonb; BEGIN
  PERFORM t_reset();
  -- B1 below ₹250: the ₹9 product is charged its normal price.
  o := t_price('c1', jsonb_build_array(t_i('atta', 2, '1 kg'), t_i('salt', 1)));
  PERFORM t_eq('B1 rows', t_rows(o), 'Atta (1 kg) 60x2 | Salt 1kg 30x1');
  PERFORM t_eq('B1 total', t_total(o), 200::numeric);
  PERFORM t_eq('B1 no offer lines', jsonb_array_length(o->'result'->'offer_lines'), 0);
  -- B2 above ₹250: unlocked.
  o := t_price('c1', jsonb_build_array(t_i('rice', 1), t_i('salt', 1)));
  PERFORM t_eq('B2 rows', t_rows(o), 'Rice 5kg 300x1 | Salt 1kg 9x1*');
  PERFORM t_eq('B2 total', t_total(o), 359::numeric);
  PERFORM t_eq('B2 savings', trim_scale((o->'result'->>'offer_savings')::numeric), 21::numeric);
  PERFORM t_eq('B2 regular price kept on the row', (SELECT (i->>'regular_price')::numeric FROM jsonb_array_elements(o->'items') i WHERE i->>'offer_id' IS NOT NULL), 30::numeric);
  -- B3 the ₹9 product never counts toward ₹250: 240 + 30 = 270, but only 240 qualifies.
  o := t_price('c1', jsonb_build_array(t_i('atta', 4, '1 kg'), t_i('salt', 1)));
  PERFORM t_eq('B3 rows', t_rows(o), 'Atta (1 kg) 60x4 | Salt 1kg 30x1');
  -- B4 exactly ₹250 qualifies; the member price (₹240) of the same cart does not.
  o := t_price('c1', jsonb_build_array(t_i('ghee', 1), t_i('salt', 1)));
  PERFORM t_eq('B4 non-member at 250', t_rows(o), 'Ghee 250x1 | Salt 1kg 9x1*');
  o := t_price('c2', jsonb_build_array(t_i('ghee', 1), t_i('salt', 1)));
  PERFORM t_eq('B4 member at 240', t_rows(o), 'Ghee 240x1 | Salt 1kg 28x1');
  -- B5 mixed quantities: 1 unit at ₹9, the other 2 at the normal price; stock -3 once.
  o := t_price('c1', jsonb_build_array(t_i('rice', 1), t_i('salt', 3)));
  PERFORM t_eq('B5 rows', t_rows(o), 'Rice 5kg 300x1 | Salt 1kg 9x1* | Salt 1kg 30x2');
  PERFORM t_eq('B5 total', t_total(o), 419::numeric);
  PERFORM t_eq('B5 stock', (o->'stock'->>(SELECT id::text FROM products WHERE slug = 'salt'))::integer, 47);
  -- B6 two ₹9 products, 1 per order: one unit at ₹9, on the line that saves most (tea).
  o := t_price('c1', jsonb_build_array(t_i('rice', 1), t_i('salt', 1), t_i('tea', 1)));
  PERFORM t_eq('B6 rows', t_rows(o), 'Rice 5kg 300x1 | Salt 1kg 30x1 | Tea 9x1*');
  -- B7 ₹9 on tea would leave 120 + 60 + 30 = 210 (< 250), so the ₹9 unit moves
  -- to salt: 2x120 + 60 = 300 qualifies. Normal-priced units of ₹9 products count.
  o := t_price('c1', jsonb_build_array(t_i('tea', 2), t_i('atta', 1, '1 kg'), t_i('salt', 1)));
  PERFORM t_eq('B7 rows', t_rows(o), 'Atta (1 kg) 60x1 | Salt 1kg 9x1* | Tea 120x2');
  RAISE NOTICE 'B1-B7 ok (₹9 unlock, threshold, member price, mixed quantities)';
END $$;

-- ---------------------------------------------------------------------------
-- Festival / Deal of the Day, overlap, variants, audience
-- ---------------------------------------------------------------------------
DO $$ DECLARE o jsonb; BEGIN
  PERFORM t_reset();
  PERFORM t_add_offer('f1', 'festival', 'oil', 150, 2);
  PERFORM t_add_offer('d1', 'deal_of_day', 'oil', 140, 1);
  -- B8 overlap: the cheapest offer first, each unit once; extra units at the next offer.
  o := t_price('c1', jsonb_build_array(t_i('rice', 1), t_i('salt', 1), t_i('oil', 4)));
  PERFORM t_eq('B8 rows', t_rows(o), 'Oil 1L 140x1* | Oil 1L 150x2* | Oil 1L 200x1 | Rice 5kg 300x1 | Salt 1kg 9x1*');
  PERFORM t_eq('B8 oil units', (SELECT sum((i->>'quantity')::int) FROM jsonb_array_elements(o->'items') i WHERE i->>'product_name' = 'Oil 1L')::int, 4);
  -- regular base = rice 300 + 1 oil 200 = 500 -> free delivery; subtotal 300+9+140+300+200 = 949.
  PERFORM t_eq('B8 total', t_total(o), 949::numeric);
  -- B9 free delivery ignores promotional units: base 300 (< 500) though the subtotal is 590.
  o := t_price('c1', jsonb_build_array(t_i('rice', 1), t_i('oil', 2)));
  PERFORM t_eq('B9 shipping', trim_scale((o->'result'->>'shipping_amount')::numeric), 50::numeric);
  PERFORM t_eq('B9 total', t_total(o), 640::numeric);
  -- B10 variant offer: only the chosen pack, 3 per order.
  PERFORM t_add_offer('a1', 'festival', 'atta', 230, 3, '5 kg');
  o := t_price('c1', jsonb_build_array(t_i('atta', 4, '5 kg'), t_i('atta', 1, '1 kg')));
  PERFORM t_eq('B10 rows', t_rows(o), 'Atta (1 kg) 60x1 | Atta (5 kg) 230x3* | Atta (5 kg) 270x1');
  -- B11 never above the normal price: rice at 290 for a non-member (300), not for a member (280).
  PERFORM t_add_offer('b1', 'festival', 'rice', 290, 5);
  o := t_price('c1', jsonb_build_array(t_i('rice', 1)));
  PERFORM t_eq('B11 non-member', t_rows(o), 'Rice 5kg 290x1*');
  o := t_price('c2', jsonb_build_array(t_i('rice', 1)));
  PERFORM t_eq('B11 member', t_rows(o), 'Rice 5kg 280x1');
  o := t_price('c5', jsonb_build_array(t_i('rice', 1)));
  PERFORM t_eq('B11 founding member', t_rows(o), 'Rice 5kg 280x1');
  -- B12 registration switched off: everyone pays the member price; offers compare against it.
  INSERT INTO platform_settings(key, value) VALUES ('registration_settings', '{"registration_enabled": false}');
  o := t_price('c1', jsonb_build_array(t_i('rice', 1), t_i('salt', 1)));
  PERFORM t_eq('B12 registration off', t_rows(o), 'Rice 5kg 280x1 | Salt 1kg 9x1*');
  DELETE FROM platform_settings WHERE key = 'registration_settings';
  -- B13 audience.
  PERFORM t_add_offer('c1', 'festival', 'ghee', 200, 5, NULL, NULL, 'members');
  PERFORM t_add_offer('e1', 'festival', 'ghee', 210, 5, NULL, NULL, 'non_members');
  PERFORM t_eq('B13 non-member', t_rows(t_price('c1', jsonb_build_array(t_i('ghee', 1)))), 'Ghee 210x1*');
  PERFORM t_eq('B13 member', t_rows(t_price('c2', jsonb_build_array(t_i('ghee', 1)))), 'Ghee 200x1*');
  RAISE NOTICE 'B8-B13 ok (overlap, free delivery, variants, never above normal price, registration off, audience)';
END $$;

-- ---------------------------------------------------------------------------
-- Coupons with offers; never negative
-- ---------------------------------------------------------------------------
DO $$ DECLARE o jsonb; BEGIN
  PERFORM t_reset();
  PERFORM t_add_offer('f1', 'festival', 'oil', 150, 2);
  -- B14 10% on regular units only: 10% of 300, not of 309.
  o := t_price('c1', jsonb_build_array(t_i('rice', 1), t_i('salt', 1)), 'PCT10');
  PERFORM t_eq('B14 discount', trim_scale((o->'result'->>'discount_amount')::numeric), 30::numeric);
  PERFORM t_eq('B14 total', t_total(o), 329::numeric);
  -- B15 the coupon minimum ignores offer units: 2 oil at 150 = 300, regular base 0 < 200.
  o := t_price('c1', jsonb_build_array(t_i('oil', 2)), 'PCT10');
  PERFORM t_eq('B15 refused', o->'result'->>'error', 'Invalid or expired coupon code');
  -- B16 a flat coupon never discounts offer units, and the total never goes negative.
  o := t_price('c1', jsonb_build_array(t_i('rice', 1), t_i('salt', 1)), 'FLAT999');
  PERFORM t_eq('B16 discount capped at the regular base', trim_scale((o->'result'->>'discount_amount')::numeric), 300::numeric);
  PERFORM t_eq('B16 total', t_total(o), 59::numeric);
  o := t_price('c1', jsonb_build_array(t_i('oil', 1)), 'FLAT999');
  PERFORM t_eq('B16b offer-only cart', t_total(o), 200::numeric);   -- 150 + 50 delivery; nothing to discount
  -- B17 coupon usage counted once, as before.
  PERFORM t_eq('B17 coupon usage', (o->'coupons'->>'FLAT999')::int, 1);
  RAISE NOTICE 'B14-B17 ok (coupons on regular units only, no negative totals)';
END $$;

-- ---------------------------------------------------------------------------
-- Not live: expired, scheduled, switched off, item/product/variant off, master off
-- ---------------------------------------------------------------------------
DO $$ DECLARE o jsonb; v_cart jsonb; BEGIN
  PERFORM t_reset();
  v_cart := jsonb_build_array(t_i('rice', 1), t_i('salt', 1));
  UPDATE offers SET starts_at = now() - interval '2 days', ends_at = now() - interval '1 minute';
  PERFORM t_eq('B18 expired', t_rows(t_price('c1', v_cart)), 'Rice 5kg 300x1 | Salt 1kg 30x1');
  UPDATE offers SET starts_at = now() + interval '1 hour', ends_at = NULL;
  PERFORM t_eq('B18 scheduled', t_rows(t_price('c1', v_cart)), 'Rice 5kg 300x1 | Salt 1kg 30x1');
  UPDATE offers SET starts_at = now() - interval '1 hour', is_active = false;
  PERFORM t_eq('B18 switched off', t_rows(t_price('c1', v_cart)), 'Rice 5kg 300x1 | Salt 1kg 30x1');
  UPDATE offers SET is_active = true;
  UPDATE offer_items SET is_active = false WHERE product_id = (SELECT id FROM products WHERE slug = 'salt');
  PERFORM t_eq('B18 item off', t_rows(t_price('c1', v_cart)), 'Rice 5kg 300x1 | Salt 1kg 30x1');
  UPDATE offer_items SET is_active = true;
  UPDATE platform_settings SET value = '{"enabled": false}' WHERE key = 'offers_settings';
  o := t_price('c1', v_cart);
  PERFORM t_eq('B18 master off', t_rows(o), 'Rice 5kg 300x1 | Salt 1kg 30x1');
  PERFORM t_eq('B18 master off: no offer keys', o->'result' ? 'offer_lines', false);
  UPDATE platform_settings SET value = '{"enabled": true}' WHERE key = 'offers_settings';
  -- old app: no apply_offers
  PERFORM t_eq('B18 old app', t_rows(public.t_run(jsonb_build_object('uid', t_uid('c1'), 'items', v_cart, 'ship', '{"address_line1":"x"}'::jsonb))), 'Rice 5kg 300x1 | Salt 1kg 30x1');
  PERFORM t_eq('B18 live again', t_rows(t_price('c1', v_cart)), 'Rice 5kg 300x1 | Salt 1kg 9x1*');
  -- variant switched off
  PERFORM t_add_offer('a1', 'festival', 'atta', 230, 3, '5 kg');
  UPDATE product_variants SET is_active = false WHERE label = '5 kg';
  PERFORM t_eq('B18 variant off', t_price('c1', jsonb_build_array(t_i('atta', 1, '5 kg')))->'result'->>'error', 'Atta selected option is unavailable');
  RAISE NOTICE 'B18 ok (expired, scheduled, switched off, item off, master off, old app, variant off)';
END $$;

-- ---------------------------------------------------------------------------
-- Limits: per customer (day / whole offer), total cap, reservations, stock
-- ---------------------------------------------------------------------------
DO $$ DECLARE o jsonb; v_cart jsonb; v_oid uuid; BEGIN
  PERFORM t_reset();
  v_cart := jsonb_build_array(t_i('rice', 1), t_i('salt', 1));
  -- B19 a completed order uses today's ₹9 allowance (wallet-only order, priced live).
  o := t_order('c4', v_cart, '{}', true);
  PERFORM t_eq('B19 first order', t_total(jsonb_build_object('result', o)), 0::numeric);
  v_oid := (o->>'order_id')::uuid;
  PERFORM t_eq('B19 offer row saved', (SELECT count(*) FROM order_items WHERE order_id = v_oid AND offer_id IS NOT NULL)::int, 1);
  PERFORM t_eq('B19 second order today', t_rows(t_price('c4', v_cart)), 'Rice 5kg 300x1 | Salt 1kg 30x1');
  PERFORM t_eq('B19 another customer unaffected', t_rows(t_price('c1', v_cart)), 'Rice 5kg 300x1 | Salt 1kg 9x1*');
  -- B20 yesterday's order doesn't count for a per-day limit...
  UPDATE orders SET created_at = now() - interval '1 day' WHERE id = v_oid;
  PERFORM t_eq('B20 next day', t_rows(t_price('c4', v_cart)), 'Rice 5kg 300x1 | Salt 1kg 9x1*');
  -- ...but does for a whole-offer limit.
  UPDATE offers SET customer_limit_period = 'offer';
  PERFORM t_eq('B20 whole offer', t_rows(t_price('c4', v_cart)), 'Rice 5kg 300x1 | Salt 1kg 30x1');
  -- B21 a cancelled or returned order gives the allowance back; an unpaid one doesn't use it.
  UPDATE orders SET status = 'cancelled' WHERE id = v_oid;
  PERFORM t_eq('B21 cancelled', t_rows(t_price('c4', v_cart)), 'Rice 5kg 300x1 | Salt 1kg 9x1*');
  UPDATE orders SET status = 'returned' WHERE id = v_oid;
  PERFORM t_eq('B21 returned', t_rows(t_price('c4', v_cart)), 'Rice 5kg 300x1 | Salt 1kg 9x1*');
  UPDATE orders SET status = 'pending', payment_status = 'pending' WHERE id = v_oid;
  PERFORM t_eq('B21 unpaid', t_rows(t_price('c4', v_cart)), 'Rice 5kg 300x1 | Salt 1kg 9x1*');
  UPDATE orders SET status = 'delivered', payment_status = 'completed' WHERE id = v_oid;
  PERFORM t_eq('B21 delivered', t_rows(t_price('c4', v_cart)), 'Rice 5kg 300x1 | Salt 1kg 30x1');

  -- B22 total cap 5: 4 sold, so 1 left for the next customer.
  PERFORM t_reset();
  PERFORM t_add_offer('f1', 'festival', 'oil', 150, 2, NULL, 5);
  PERFORM t_order('c4', jsonb_build_array(t_i('oil', 2)), '{}', true);
  UPDATE orders SET created_at = now() - interval '1 hour';
  PERFORM t_order('c4', jsonb_build_array(t_i('oil', 2)), '{}', true);
  PERFORM t_eq('B22 sold', offers_units_used('3b000000-0000-0000-0000-0000000000f1'), 4);
  PERFORM t_eq('B22 last unit', t_rows(t_price('c1', jsonb_build_array(t_i('oil', 2)))), 'Oil 1L 150x1* | Oil 1L 200x1');
  -- B23 another customer's payment in progress holds that unit (30 min)...
  INSERT INTO offer_quote_locks (user_id, lines, quoted_total, reserve_until, honour_until)
  VALUES (t_uid('c7'), jsonb_build_array(jsonb_build_object('offer_id', '3b000000-0000-0000-0000-0000000000f1', 'units', 1)), 200, now() + interval '30 minutes', now() + interval '1 day');
  PERFORM t_eq('B23 reserved by someone else', t_rows(t_price('c1', jsonb_build_array(t_i('oil', 2)))), 'Oil 1L 200x2');
  -- ...but not the same customer's own, and not once expired or replaced.
  PERFORM t_eq('B23 own reservation', t_rows(t_price('c7', jsonb_build_array(t_i('oil', 2)))), 'Oil 1L 150x1* | Oil 1L 200x1');
  UPDATE offer_quote_locks SET reserve_until = now() - interval '1 second';
  PERFORM t_eq('B23 expired reservation', t_rows(t_price('c1', jsonb_build_array(t_i('oil', 2)))), 'Oil 1L 150x1* | Oil 1L 200x1');
  UPDATE offer_quote_locks SET reserve_until = now() + interval '30 minutes', superseded_at = now();
  PERFORM t_eq('B23 replaced reservation', t_rows(t_price('c1', jsonb_build_array(t_i('oil', 2)))), 'Oil 1L 150x1* | Oil 1L 200x1');

  -- B24 per-customer limit on a festival offer (2 per customer for the whole offer).
  PERFORM t_reset();
  PERFORM t_add_offer('f2', 'festival', 'oil', 150, 5, NULL, NULL, 'all', 2);
  PERFORM t_order('c4', jsonb_build_array(t_i('oil', 1)), '{}', true);
  PERFORM t_eq('B24 one left', t_rows(t_price('c4', jsonb_build_array(t_i('oil', 3)))), 'Oil 1L 150x1* | Oil 1L 200x2');

  -- B25 stock is never bypassed by an offer.
  PERFORM t_add_offer('51', 'festival', 'saffron', 50, 5);
  PERFORM t_eq('B25 out of stock', t_price('c1', jsonb_build_array(t_i('saffron', 2)))->'result'->>'code', 'OUT_OF_STOCK');
  PERFORM t_eq('B25 in stock', t_rows(t_price('c1', jsonb_build_array(t_i('saffron', 1)))), 'Saffron 50x1*');
  RAISE NOTICE 'B19-B25 ok (per-customer day/offer limits, cancel/return, total cap, reservations, stock)';
END $$;

-- ---------------------------------------------------------------------------
-- Razorpay payment-first: snapshot, offer changes mid-payment, retries,
-- duplicate callbacks, double payments, tampering
-- ---------------------------------------------------------------------------
DO $$ DECLARE q jsonb; q2 jsonb; r jsonb; v_cart jsonb; v_lock offer_quote_locks%ROWTYPE; v_orders integer; BEGIN
  PERFORM t_reset();
  v_cart := jsonb_build_array(t_i('rice', 1), t_i('salt', 1));
  -- B26 the quote saves the decision behind the amount to charge.
  q := t_quote('c1', v_cart);
  PERFORM t_eq('B26 quote total', trim_scale((q->>'total_amount')::numeric), 359::numeric);
  PERFORM t_eq('B26 quote id', q ? 'offer_quote_id', true);
  SELECT * INTO v_lock FROM offer_quote_locks WHERE id = (q->>'offer_quote_id')::uuid;
  PERFORM t_eq('B26 snapshot total', v_lock.quoted_total, 359::numeric);
  PERFORM t_eq('B26 snapshot units', (v_lock.lines->0->>'units')::int, 1);
  PERFORM t_eq('B26 quote left no order or stock change', (SELECT count(*) FROM orders)::int, 0);
  PERFORM t_eq('B26 stock untouched', (SELECT stock_quantity FROM products WHERE slug = 'salt'), 50);
  -- B27 while the customer pays, the admin raises the price, ends the offer,
  -- switches it off and turns the master switch off: the paid order still
  -- uses the quoted price and matches the amount charged.
  UPDATE offer_items SET offer_price = 19;
  UPDATE offers SET is_active = false;
  UPDATE platform_settings SET value = '{"enabled": false}' WHERE key = 'offers_settings';
  r := t_paid('pay_1', 359, 'c1', t_payload(v_cart, q));
  PERFORM t_eq('B27 paid order', r->>'success', 'true');
  PERFORM t_eq('B27 total', trim_scale((r->>'total_amount')::numeric), 359::numeric);
  PERFORM t_eq('B27 offer row at quoted price', (SELECT product_price FROM order_items WHERE order_id = (r->>'order_id')::uuid AND offer_id IS NOT NULL), 9::numeric);
  PERFORM t_eq('B27 paid', (SELECT payment_status::text FROM orders WHERE id = (r->>'order_id')::uuid), 'completed');
  PERFORM t_eq('B27 internal keys not saved on the order', (SELECT shipping_address ? 'offer_quote_id' OR shipping_address ? 'apply_offers' FROM orders WHERE id = (r->>'order_id')::uuid), false);
  PERFORM t_eq('B27 snapshot used', (SELECT consumed_order_id FROM offer_quote_locks WHERE id = v_lock.id), (r->>'order_id')::uuid);
  PERFORM t_eq('B27 stock', (SELECT stock_quantity FROM products WHERE slug = 'salt'), 49);
  -- B28 the same payment reported again (client + webhook + sweep): one order.
  r := t_paid('pay_1', 359, 'c1', t_payload(v_cart, q));
  PERFORM t_eq('B28 replay', r->>'existing', 'true');
  PERFORM t_eq('B28 one order', (SELECT count(*) FROM orders)::int, 1);
  -- B29 a second, different payment for the same checkout can't reuse the snapshot -> refund path.
  r := t_paid('pay_2', 359, 'c1', t_payload(v_cart, q));
  PERFORM t_eq('B29 double payment refused', r->>'error', 'The price check for this payment was already used');
  PERFORM t_eq('B29 still one order', (SELECT count(*) FROM orders)::int, 1);
  PERFORM t_eq('B29 stock not taken', (SELECT stock_quantity FROM products WHERE slug = 'salt'), 49);
  RAISE NOTICE 'B26-B29 ok (snapshot, offer changed/ended/switched off mid-payment, duplicate callback, double payment)';

  -- B30 a failed payment then a retry: the retry's new quote replaces the old
  -- reservation; paying the retry works; the abandoned one can't also get the
  -- once-per-day ₹9 unit.
  PERFORM t_reset();
  q := t_quote('c1', v_cart);
  q2 := t_quote('c1', v_cart);
  PERFORM t_eq('B30 old reservation replaced', (SELECT superseded_at IS NOT NULL FROM offer_quote_locks WHERE id = (q->>'offer_quote_id')::uuid), true);
  PERFORM t_eq('B30 retry quoted the offer', trim_scale((q2->>'total_amount')::numeric), 359::numeric);
  r := t_paid('pay_3', 359, 'c1', t_payload(v_cart, q2));
  PERFORM t_eq('B30 retry paid', r->>'success', 'true');
  r := t_paid('pay_4', 359, 'c1', t_payload(v_cart, q));
  PERFORM t_eq('B30 abandoned one also paid -> refused', r->>'error', 'The offer limit for this customer was already used');
  PERFORM t_eq('B30 one order', (SELECT count(*) FROM orders)::int, 1);

  -- B31 the total changed while paying (wallet balance changed): refused, never silently over/under-charged.
  PERFORM t_reset();
  q := t_quote('c3', v_cart, NULL, true);
  PERFORM t_eq('B31 quote with wallet', trim_scale((q->>'total_amount')::numeric), 259::numeric);
  UPDATE wallets SET balance = balance + 50, purchase_only_balance = purchase_only_balance + 50 WHERE user_id = t_uid('c3');
  r := t_paid('pay_5', 259, 'c3', t_payload(v_cart, q, NULL, true));
  PERFORM t_eq('B31 overpaid refused', r->>'error', 'The order total changed while you were paying');
  PERFORM t_eq('B31 wallet untouched', (SELECT balance FROM wallets WHERE user_id = t_uid('c3')), 150::numeric);
  PERFORM t_eq('B31 snapshot still unused', (SELECT consumed_at FROM offer_quote_locks WHERE id = (q->>'offer_quote_id')::uuid), NULL::timestamptz);
  -- underpaid (captured less than quoted) is still refused by place_paid_order, as before
  UPDATE wallets SET balance = 100, purchase_only_balance = 60 WHERE user_id = t_uid('c3');
  r := t_paid('pay_6', 200, 'c3', t_payload(v_cart, q, NULL, true));
  PERFORM t_eq('B31 underpaid refused', left(r->>'error', 11), 'Paid amount');
  r := t_paid('pay_7', 259, 'c3', t_payload(v_cart, q, NULL, true));
  PERFORM t_eq('B31 exact amount accepted', r->>'success', 'true');
  PERFORM t_eq('B31 wallet used', (SELECT wallet_amount_used FROM orders WHERE id = (r->>'order_id')::uuid), 100::numeric);

  -- B32 an expired snapshot (paid > 24 h later) is refused.
  PERFORM t_reset();
  q := t_quote('c1', v_cart);
  UPDATE offer_quote_locks SET honour_until = now() - interval '1 second';
  PERFORM t_eq('B32 expired', t_paid('pay_8', 359, 'c1', t_payload(v_cart, q))->>'error', 'The price check for this payment has expired');

  -- B33 tampering: another customer's snapshot, a changed cart, a forged id from the browser.
  PERFORM t_reset();
  q := t_quote('c1', v_cart);
  PERFORM t_eq('B33 other customer''s snapshot', t_paid('pay_9', 359, 'c2', t_payload(v_cart, q))->>'error', 'The price check for this payment was not found');
  PERFORM t_eq('B33 cart changed', t_paid('pay_10', 359, 'c1', t_payload(jsonb_build_array(t_i('rice', 1), t_i('tea', 1)), q))->>'error', 'The cart changed after the price check');
  PERFORM t_eq('B33 cart changed (fewer units)', t_paid('pay_11', 350, 'c1', t_payload(jsonb_build_array(t_i('rice', 1)), q))->>'error', 'The cart changed after the price check');
  -- A signed-in customer calling place_order_atomic with a made-up snapshot id gets live prices, nothing more.
  UPDATE offer_quote_locks SET lines = jsonb_set(lines, '{0,unit_price}', '1');
  PERFORM t_as('c1', 'authenticated');
  r := place_order_atomic(t_uid('c1'), jsonb_build_array(t_i('rice', 1), t_i('salt', 3)),
         jsonb_build_object('address_line1', 'x', 'apply_offers', true, 'offer_quote_id', q->>'offer_quote_id'), 'delivery', NULL, NULL, false, 'online', NULL, NULL, 'rzp:forged');
  PERFORM t_eq('B33 forged id ignored', trim_scale((r->>'total_amount')::numeric), 419::numeric);
  PERFORM t_eq('B33 forged id: live mode', r->>'offer_mode', 'live');
  PERFORM t_eq('B33 snapshot untouched', (SELECT consumed_at FROM offer_quote_locks WHERE id = (q->>'offer_quote_id')::uuid), NULL::timestamptz);
  RAISE NOTICE 'B30-B33 ok (retry, total changed mid-payment, under/overpayment, expiry, tampering)';

  -- B34 an offer deleted while the customer pays: the order is still created
  -- at the quoted price; the row just has no offer link.
  PERFORM t_reset();
  q := t_quote('c1', v_cart);
  DELETE FROM offers;
  r := t_paid('pay_12', 359, 'c1', t_payload(v_cart, q));
  PERFORM t_eq('B34 order', r->>'success', 'true');
  PERFORM t_eq('B34 row', (SELECT format('%s|%s|%s', trim_scale(product_price), offer_id, trim_scale(regular_price)) FROM order_items WHERE order_id = (r->>'order_id')::uuid AND product_price = 9), '9||30');

  -- B35 a checkout that quoted no offer is held to that too: an offer that
  -- starts mid-payment doesn't lower the paid order below what was charged.
  PERFORM t_reset();
  UPDATE offers SET is_active = false;
  q := t_quote('c1', v_cart);
  PERFORM t_eq('B35 no offer quoted', trim_scale((q->>'total_amount')::numeric), 380::numeric);
  UPDATE offers SET is_active = true;
  r := t_paid('pay_13', 380, 'c1', t_payload(v_cart, q));
  PERFORM t_eq('B35 charged price kept', trim_scale((r->>'total_amount')::numeric), 380::numeric);
  RAISE NOTICE 'B34-B35 ok (offer deleted mid-payment, offer started mid-payment)';
END $$;

-- ---------------------------------------------------------------------------
-- Total-units cap at payment time (cap 1, festival oil ₹150, 1 per order):
-- a payment never pushes an offer past its cap, whatever the timing.
-- Oil 1L at the offer price + ₹50 delivery = ₹200; at the normal price ₹250.
-- ---------------------------------------------------------------------------
DO $$ DECLARE qa jsonb; qb jsonb; r jsonb; v_cart jsonb; v_cap uuid := '3b000000-0000-0000-0000-0000000000ca'; BEGIN
  v_cart := jsonb_build_array(t_i('oil', 1));

  -- B42 A's hold expires, B takes the last unit and pays; A pays late -> refused (refund), cap kept.
  PERFORM t_reset(); UPDATE offers SET is_active = false;
  PERFORM t_add_offer('ca', 'festival', 'oil', 150, 1, NULL, 1);
  qa := t_quote('c1', v_cart);
  PERFORM t_eq('B42 A quoted the offer', trim_scale((qa->>'total_amount')::numeric), 200::numeric);
  qb := t_quote('c6', v_cart);
  PERFORM t_eq('B42 B waits behind A''s hold', trim_scale((qb->>'total_amount')::numeric), 250::numeric);
  UPDATE offer_quote_locks SET reserve_until = now() - interval '1 second' WHERE id = (qa->>'offer_quote_id')::uuid;
  qb := t_quote('c6', v_cart);
  PERFORM t_eq('B42 B gets it once A''s hold expired', trim_scale((qb->>'total_amount')::numeric), 200::numeric);
  PERFORM t_eq('B42 B pays', t_paid('pay_b42', 200, 'c6', t_payload(v_cart, qb))->>'success', 'true');
  r := t_paid('pay_a42', 200, 'c1', t_payload(v_cart, qa));
  PERFORM t_eq('B42 A refused', r->>'error', 'This offer sold out while you were paying');
  PERFORM t_eq('B42 cap kept', offers_units_used(v_cap), 1);
  PERFORM t_eq('B42 one order', (SELECT count(*) FROM orders)::int, 1);
  PERFORM t_eq('B42 A''s snapshot unused (payment goes to refund)', (SELECT consumed_at FROM offer_quote_locks WHERE id = (qa->>'offer_quote_id')::uuid), NULL::timestamptz);

  -- B43 A's hold expired but nobody took the unit: A's late payment still gets its order.
  PERFORM t_reset(); UPDATE offers SET is_active = false;
  PERFORM t_add_offer('ca', 'festival', 'oil', 150, 1, NULL, 1);
  qa := t_quote('c1', v_cart);
  UPDATE offer_quote_locks SET reserve_until = now() - interval '40 minutes';
  r := t_paid('pay_a43', 200, 'c1', t_payload(v_cart, qa));
  PERFORM t_eq('B43 late payment accepted', r->>'success', 'true');
  PERFORM t_eq('B43 cap', offers_units_used(v_cap), 1);

  -- B44 inside the hold, even after the offer is switched off and another
  -- customer has quoted, A's payment is honoured and the cap still holds.
  PERFORM t_reset(); UPDATE offers SET is_active = false;
  PERFORM t_add_offer('ca', 'festival', 'oil', 150, 1, NULL, 1);
  qa := t_quote('c1', v_cart);
  qb := t_quote('c6', v_cart);
  PERFORM t_eq('B44 B normal price', trim_scale((qb->>'total_amount')::numeric), 250::numeric);
  UPDATE offers SET is_active = false WHERE id = v_cap;
  PERFORM t_eq('B44 A paid', t_paid('pay_a44', 200, 'c1', t_payload(v_cart, qa))->>'success', 'true');
  PERFORM t_eq('B44 B paid at the normal price', t_paid('pay_b44', 250, 'c6', t_payload(v_cart, qb))->>'success', 'true');
  PERFORM t_eq('B44 cap', offers_units_used(v_cap), 1);

  -- B45 retry: A quotes twice (the first payment seemed to fail); the first
  -- one that is paid gets the unit, the other is refused, never both.
  PERFORM t_reset(); UPDATE offers SET is_active = false;
  PERFORM t_add_offer('ca', 'festival', 'oil', 150, 1, NULL, 1);
  qa := t_quote('c1', v_cart);
  qb := t_quote('c1', v_cart);
  PERFORM t_eq('B45 retry quoted the offer', trim_scale((qb->>'total_amount')::numeric), 200::numeric);
  PERFORM t_eq('B45 first attempt paid late', t_paid('pay_a45', 200, 'c1', t_payload(v_cart, qa))->>'success', 'true');
  r := t_paid('pay_b45', 200, 'c1', t_payload(v_cart, qb));
  PERFORM t_eq('B45 retry also paid -> refused', r->>'error', 'This offer sold out while you were paying');
  PERFORM t_eq('B45 cap', offers_units_used(v_cap), 1);

  -- B46 a failed payment (underpaid) leaves the snapshot usable; the retry
  -- payment of the same checkout succeeds; the cap is counted once.
  PERFORM t_reset(); UPDATE offers SET is_active = false;
  PERFORM t_add_offer('ca', 'festival', 'oil', 150, 1, NULL, 1);
  qa := t_quote('c1', v_cart);
  PERFORM t_eq('B46 failed payment', left(t_paid('pay_a46a', 100, 'c1', t_payload(v_cart, qa))->>'error', 11), 'Paid amount');
  PERFORM t_eq('B46 retry payment', t_paid('pay_a46b', 200, 'c1', t_payload(v_cart, qa))->>'success', 'true');
  PERFORM t_eq('B46 cap', offers_units_used(v_cap), 1);

  -- B47 the customer's own wallet order takes the unit their online payment
  -- was holding: the later online payment is refused, not oversold.
  PERFORM t_reset(); UPDATE offers SET is_active = false;
  PERFORM t_add_offer('ca', 'festival', 'oil', 150, 1, NULL, 1);
  qa := t_quote('c4', v_cart);
  PERFORM t_eq('B47 wallet order', t_order('c4', v_cart, '{}', true)->>'success', 'true');
  r := t_paid('pay_a47', 200, 'c4', t_payload(v_cart, qa));
  PERFORM t_eq('B47 online payment refused', r->>'error', 'This offer sold out while you were paying');
  PERFORM t_eq('B47 cap', offers_units_used(v_cap), 1);

  -- B48 the admin lowers the cap mid-payment below what's sold: refused, not oversold.
  PERFORM t_reset(); UPDATE offers SET is_active = false;
  PERFORM t_add_offer('ca', 'festival', 'oil', 150, 1, NULL, 2);
  PERFORM t_order('c4', v_cart, '{}', true);
  qa := t_quote('c1', v_cart);
  UPDATE offers SET total_units_cap = 1 WHERE id = v_cap;
  PERFORM t_eq('B48 refused', t_paid('pay_a48', 200, 'c1', t_payload(v_cart, qa))->>'error', 'This offer sold out while you were paying');
  RAISE NOTICE 'B42-B48 ok (cap at payment time: expired hold, late payment, inside hold, retry, failed+retry, own wallet order, cap lowered)';
END $$;

-- ---------------------------------------------------------------------------
-- Other paths: pickup, express, wallet-only, invoice consistency, preview,
-- access, protected columns
-- ---------------------------------------------------------------------------
DO $$ DECLARE o jsonb; r jsonb; v_n integer; BEGIN
  PERFORM t_reset();
  -- B36 store pickup: no delivery charge, store stock taken for the full quantity.
  o := t_price('c1', jsonb_build_array(t_i('rice', 1), t_i('salt', 1)), NULL, '{}', false, 'store_pickup');
  PERFORM t_eq('B36 pickup total', t_total(o), 309::numeric);
  PERFORM t_eq('B36 store stock', (o->'sstock'->>(SELECT id::text FROM products WHERE slug = 'rice'))::int, 4);
  -- B37 express: fee unchanged on top of the standard charge.
  o := t_price('c1', jsonb_build_array(t_i('rice', 1), t_i('salt', 1)), NULL, '{"delivery_type":"express","latitude":12.97,"longitude":77.59}');
  PERFORM t_eq('B37 express shipping', trim_scale((o->'result'->>'shipping_amount')::numeric), 99::numeric);
  PERFORM t_eq('B37 express total', t_total(o), 408::numeric);
  -- B38 wallet-only order with an offer; invoice figures add up.
  r := t_order('c4', jsonb_build_array(t_i('rice', 1), t_i('salt', 3)), '{}', true);
  PERFORM t_eq('B38 wallet used', (SELECT wallet_amount_used FROM orders WHERE id = (r->>'order_id')::uuid), 419::numeric);
  PERFORM t_eq('B38 items = subtotal', (SELECT sum(total_price) FROM order_items WHERE order_id = (r->>'order_id')::uuid),
                                      (SELECT subtotal FROM orders WHERE id = (r->>'order_id')::uuid));
  PERFORM t_eq('B38 total adds up', (SELECT subtotal - discount_amount + shipping_amount - wallet_amount_used - total_amount FROM orders WHERE id = (r->>'order_id')::uuid), 0::numeric);
  PERFORM t_eq('B38 completed', (SELECT payment_status::text FROM orders WHERE id = (r->>'order_id')::uuid), 'completed');
  -- B39 preview_checkout: server prices for the signed-in customer, nothing saved or held.
  PERFORM t_as('c1', 'authenticated');
  v_n := (SELECT count(*) FROM orders);
  r := preview_checkout(jsonb_build_array(t_i('rice', 1), t_i('salt', 1)), '{"address_line1":"x","apply_offers":true}', 'delivery', NULL, NULL, false, NULL, NULL);
  PERFORM t_eq('B39 preview total', trim_scale((r->>'total_amount')::numeric), 359::numeric);
  PERFORM t_eq('B39 preview has no ids', r ? 'order_id', false);
  PERFORM t_eq('B39 nothing saved', (SELECT count(*) FROM orders)::int, v_n);
  PERFORM t_eq('B39 no snapshot', (SELECT count(*) FROM offer_quote_locks)::int, 0);
  PERFORM t_eq('B39 stock untouched', (SELECT stock_quantity FROM products WHERE slug = 'salt'), 47);
  PERFORM set_config('test.uid', '', true);
  PERFORM t_eq('B39 preview needs sign-in', (preview_checkout('[]', '{}', 'delivery', NULL, NULL, false, NULL, NULL))->>'error', 'Not authorized');
  RAISE NOTICE 'B36-B39 ok (pickup, express, wallet-only, invoice totals, preview)';
END $$;

-- B40 access: customers can't read snapshots or call the internal helpers or quote_checkout;
-- a customer can't mark their own order item as an offer row.
DO $$ DECLARE v_oid uuid; BEGIN
  PERFORM t_reset();
  INSERT INTO orders (id, user_id, order_number) VALUES ('6a000000-0000-0000-0000-000000000001', t_uid('c1'), 'X1');
  PERFORM t_as('c1', 'authenticated');
  SET LOCAL ROLE authenticated;
  PERFORM expect_error('SELECT * FROM offer_quote_locks', 'permission denied');
  PERFORM expect_error($q$SELECT offers_allocate('00000000-0000-0000-0000-0000000000c1', '[]', false)$q$, 'permission denied');
  PERFORM expect_error($q$SELECT offers_honour_quote('00000000-0000-0000-0000-0000000000c1', gen_random_uuid())$q$, 'permission denied');
  PERFORM expect_error($q$SELECT quote_checkout('00000000-0000-0000-0000-0000000000c1', '[]', '{}')$q$, 'permission denied');
  INSERT INTO order_items (order_id, product_name, product_price, quantity, total_price, offer_id, regular_price)
  VALUES ('6a000000-0000-0000-0000-000000000001', 'Salt', 9, 1, 9, '3b000000-0000-0000-0000-000000000009', 30);
  RESET ROLE;
  PERFORM t_eq('B40 offer columns cleared', (SELECT format('%s|%s', offer_id, regular_price) FROM order_items WHERE order_id = '6a000000-0000-0000-0000-000000000001'), '|');
  SET LOCAL ROLE anon;
  PERFORM expect_error($q$SELECT preview_checkout('[]', '{}')$q$, 'permission denied');
  RESET ROLE;
  RAISE NOTICE 'B40 ok (snapshots and helpers are server-only; offer columns protected)';
END $$;

-- B41 Stage A behaviour unchanged: get_active_offers lists live offers only while the switch is on.
DO $$ BEGIN
  PERFORM t_reset();
  PERFORM t_eq('B41 on', jsonb_array_length(get_active_offers()), 1);
  UPDATE platform_settings SET value = '{"enabled": false}' WHERE key = 'offers_settings';
  PERFORM t_eq('B41 off', get_active_offers(), '[]'::jsonb);
  RAISE NOTICE 'B41 ok';
END $$;

-- Leave the database as shipped: switch off, no test data.
DO $$ BEGIN
  PERFORM t_reset();
  DELETE FROM offer_items; DELETE FROM offers; DELETE FROM orders; DELETE FROM offer_quote_locks;
  UPDATE platform_settings SET value = '{"enabled": false}' WHERE key = 'offers_settings';
END $$;
