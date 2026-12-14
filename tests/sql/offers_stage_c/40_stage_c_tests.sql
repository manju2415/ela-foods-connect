-- Offers Stage C behaviour tests. Run after the Stage B suite (uses its t_*
-- helpers) with 20261214100000_offers_stage_c_customer.sql applied.
-- Each block prints "Sn ok" or stops with an error.
\set ON_ERROR_STOP 1

-- A second ₹9 offer (tea only); the Stage B ₹9 offer keeps salt only.
-- p_per_order / p_per_customer as in the admin form (NULL = no limit).
CREATE OR REPLACE FUNCTION public.t_second_promo(p_per_order integer DEFAULT 1, p_per_customer integer DEFAULT NULL) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE v_id uuid := '3b000000-0000-0000-0000-0000000000b9';
BEGIN
  DELETE FROM offer_items WHERE offer_id = '3b000000-0000-0000-0000-000000000009' AND product_id = (SELECT id FROM products WHERE slug = 'tea');
  INSERT INTO offers (id, kind, name, starts_at, is_active, min_cart_value, max_units_per_order, max_units_per_customer, customer_limit_period)
  VALUES (v_id, 'cart_unlock', 'More Rs 9 deals', now() - interval '1 day', true, 250, p_per_order, p_per_customer, 'day');
  INSERT INTO offer_items (offer_id, product_id, offer_price) VALUES (v_id, (SELECT id FROM products WHERE slug = 'tea'), 9);
  RETURN v_id;
END $$;

-- Offer units per kind in a t_run result, e.g. 1.
CREATE OR REPLACE FUNCTION public.t_promo_units(o jsonb) RETURNS integer LANGUAGE sql AS $$
  SELECT COALESCE(sum((i->>'quantity')::integer), 0)::integer FROM jsonb_array_elements(o->'items') i
  JOIN offers f ON f.id = (i->>'offer_id')::uuid AND f.kind = 'cart_unlock';
$$;

-- Cart preview as a signed-in customer (or anon when p_user is NULL).
CREATE OR REPLACE FUNCTION public.t_cart_preview(p_user text, p_items jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r jsonb;
BEGIN
  PERFORM set_config('test.uid', COALESCE(public.t_uid(p_user)::text, ''), true);
  PERFORM set_config('request.jwt.claims', json_build_object('role', CASE WHEN p_user IS NULL THEN 'anon' ELSE 'authenticated' END)::text, true);
  r := public.get_cart_offer_preview(p_items);
  RETURN r;
END $$;

-- ---------------------------------------------------------------------------
-- Guard, hashes, re-run
-- ---------------------------------------------------------------------------
DO $$ BEGIN
  -- S0 Stage C doesn't touch the guarded checkout bodies.
  PERFORM t_eq('S0 place_order_atomic hash', (SELECT md5(regexp_replace(prosrc, '\s+', '', 'g')) FROM pg_proc WHERE proname = 'place_order_atomic'), '00804a1a2d3ffae8725e1dbde961c635');
  PERFORM t_eq('S0 quote_checkout hash', (SELECT md5(regexp_replace(prosrc, '\s+', '', 'g')) FROM pg_proc WHERE proname = 'quote_checkout'), '404c81a27249795c24862a1c2ce16675');
  PERFORM t_eq('S0 switch untouched', (SELECT value FROM platform_settings WHERE key = 'offers_settings'), '{"enabled": false}'::jsonb);
  RAISE NOTICE 'S0 ok (checkout bodies and master switch untouched)';
END $$;

-- ---------------------------------------------------------------------------
-- ₹9 rules across all ₹9 offers
-- ---------------------------------------------------------------------------
DO $$ DECLARE o jsonb; v_b uuid; BEGIN
  -- S1 two ₹9 offers, each 1 per order: still only one ₹9 unit in the order,
  -- on the line that saves most (tea 120 -> 9).
  PERFORM t_reset(); v_b := t_second_promo();
  o := t_price('c1', jsonb_build_array(t_i('rice', 1), t_i('salt', 1), t_i('tea', 1)));
  PERFORM t_eq('S1 rows', t_rows(o), 'Rice 5kg 300x1 | Salt 1kg 30x1 | Tea 9x1*');
  PERFORM t_eq('S1 promo units', t_promo_units(o), 1);
  -- S2 an offer allowing 3 per order is still held to the global 1 per order.
  UPDATE offers SET max_units_per_order = 3, max_units_per_customer = NULL WHERE id = v_b;
  o := t_price('c1', jsonb_build_array(t_i('rice', 1), t_i('tea', 3)));
  PERFORM t_eq('S2 rows', t_rows(o), 'Rice 5kg 300x1 | Tea 9x1* | Tea 120x2');
  -- S3 the limits come from offers_settings when set: 2 per order, 2 per day.
  UPDATE platform_settings SET value = value || '{"promo_max_per_order": 2, "promo_max_per_customer_per_day": 2}' WHERE key = 'offers_settings';
  o := t_price('c1', jsonb_build_array(t_i('rice', 1), t_i('tea', 3)));
  PERFORM t_eq('S3 rows', t_rows(o), 'Rice 5kg 300x1 | Tea 9x2* | Tea 120x1');
  o := t_price('c1', jsonb_build_array(t_i('rice', 1), t_i('salt', 1), t_i('tea', 1)));
  PERFORM t_eq('S3 two offers', t_rows(o), 'Rice 5kg 300x1 | Salt 1kg 9x1* | Tea 9x1*');
  -- S3b bad values fall back to 1; 0 switches ₹9 pricing off.
  UPDATE platform_settings SET value = value || '{"promo_max_per_order": "lots"}' WHERE key = 'offers_settings';
  PERFORM t_eq('S3b bad value', t_promo_units(t_price('c1', jsonb_build_array(t_i('rice', 1), t_i('tea', 3)))), 1);
  UPDATE platform_settings SET value = value || '{"promo_max_per_order": 0}' WHERE key = 'offers_settings';
  PERFORM t_eq('S3b zero', t_promo_units(t_price('c1', jsonb_build_array(t_i('rice', 1), t_i('tea', 3)))), 0);
  -- S3c festival / deal units are not limited by the ₹9 rules.
  PERFORM t_add_offer('f2', 'festival', 'oil', 150, 3);
  PERFORM t_eq('S3c festival', t_rows(t_price('c1', jsonb_build_array(t_i('oil', 3)))), 'Oil 1L 150x3*');
  RAISE NOTICE 'S1-S3 ok (one ₹9 unit per order over all ₹9 offers; limits from settings; festival unaffected)';
END $$;

DO $$ DECLARE o jsonb; r jsonb; v_b uuid; v_oid uuid; q jsonb; v_cart jsonb; BEGIN
  -- S4 one ₹9 unit per customer per IST day over all ₹9 offers: after a
  -- completed order with ₹9 salt, ₹9 tea (another offer, no limit of its
  -- own) is charged its normal price the same day.
  PERFORM t_reset(); v_b := t_second_promo(1, NULL);
  r := t_order('c4', jsonb_build_array(t_i('rice', 1), t_i('salt', 1)), '{}', true);
  PERFORM t_eq('S4 first order', r->>'success', 'true');
  PERFORM t_eq('S4 first order paid', (SELECT payment_status::text FROM orders WHERE id = (r->>'order_id')::uuid), 'completed');
  PERFORM t_eq('S4 used today', offers_promo_units_today(t_uid('c4')), 1);
  o := t_price('c4', jsonb_build_array(t_i('rice', 1), t_i('tea', 1)));
  PERFORM t_eq('S4 second order same day', t_rows(o), 'Rice 5kg 300x1 | Tea 120x1');
  -- Another customer is unaffected.
  PERFORM t_eq('S4 other customer', t_rows(t_price('c1', jsonb_build_array(t_i('rice', 1), t_i('tea', 1)))), 'Rice 5kg 300x1 | Tea 9x1*');
  -- S5 yesterday's ₹9 order doesn't count today.
  UPDATE orders SET created_at = now() - interval '1 day' WHERE id = (r->>'order_id')::uuid;
  PERFORM t_eq('S5 new day', t_rows(t_price('c4', jsonb_build_array(t_i('rice', 1), t_i('tea', 1)))), 'Rice 5kg 300x1 | Tea 9x1*');
  -- S6 a cancelled or returned ₹9 order gives the allowance back; an unpaid one never took it.
  UPDATE orders SET created_at = now(), status = 'cancelled' WHERE id = (r->>'order_id')::uuid;
  PERFORM t_eq('S6 cancelled', offers_promo_units_today(t_uid('c4')), 0);
  UPDATE orders SET status = 'returned' WHERE id = (r->>'order_id')::uuid;
  PERFORM t_eq('S6 returned', offers_promo_units_today(t_uid('c4')), 0);
  UPDATE orders SET status = 'pending', payment_status = 'pending' WHERE id = (r->>'order_id')::uuid;
  PERFORM t_eq('S6 unpaid', offers_promo_units_today(t_uid('c4')), 0);
  UPDATE orders SET payment_status = 'completed' WHERE id = (r->>'order_id')::uuid;

  -- S7 Razorpay: quoted with ₹9 tea, then the customer's own wallet order
  -- takes today's ₹9 unit (salt, other offer) before the payment lands: the
  -- payment is refused (-> needs_refund), never a second ₹9 unit.
  PERFORM t_reset(); v_b := t_second_promo(1, NULL);
  v_cart := jsonb_build_array(t_i('rice', 1), t_i('tea', 1));
  q := t_quote('c4', v_cart);
  PERFORM t_eq('S7 quote has ₹9', (SELECT count(*) FROM jsonb_array_elements(q->'offer_lines') a WHERE a->>'kind' = 'cart_unlock')::integer, 1);
  PERFORM t_eq('S7 wallet order', t_order('c4', jsonb_build_array(t_i('rice', 1), t_i('salt', 1)), '{}', true)->>'success', 'true');
  r := t_paid('pay_s7', (q->>'total_amount')::numeric, 'c4', t_payload(v_cart, q));
  PERFORM t_eq('S7 payment refused', r->>'error', 'The ₹9 offer for today was already used');
  PERFORM t_eq('S7 one ₹9 unit today', offers_promo_units_today(t_uid('c4')), 1);
  PERFORM t_eq('S7 no order for the payment', (SELECT count(*) FROM orders WHERE idempotency_key = 'rzp:pay_s7')::integer, 0);

  -- S8 the same payment is honoured when nothing else used the allowance,
  -- even if the ₹9 offer ended meanwhile (Stage B snapshot behaviour kept).
  PERFORM t_reset(); v_b := t_second_promo(1, NULL);
  q := t_quote('c1', v_cart);
  UPDATE offers SET is_active = false WHERE id = v_b;
  r := t_paid('pay_s8', (q->>'total_amount')::numeric, 'c1', t_payload(v_cart, q));
  PERFORM t_eq('S8 paid', r->>'success', 'true');
  PERFORM t_eq('S8 ₹9 row', (SELECT string_agg(format('%s %s', product_name, trim_scale(product_price)), ',' ORDER BY product_name)
                            FROM order_items WHERE order_id = (r->>'order_id')::uuid), 'Rice 5kg 300,Tea 9');
  PERFORM t_eq('S8 total = charged', (SELECT trim_scale(total_amount) FROM orders WHERE id = (r->>'order_id')::uuid), trim_scale((q->>'total_amount')::numeric));
  -- Replay of the same payment: one order.
  r := t_paid('pay_s8', (q->>'total_amount')::numeric, 'c1', t_payload(v_cart, q));
  PERFORM t_eq('S8 replay', (SELECT count(*) FROM orders WHERE idempotency_key = 'rzp:pay_s8')::integer, 1);
  RAISE NOTICE 'S4-S8 ok (one ₹9 unit per customer per day over all ₹9 offers; cancel/return; Razorpay payment re-checked)';
END $$;

-- ---------------------------------------------------------------------------
-- Coupons, threshold, server-side prices with Stage C applied
-- ---------------------------------------------------------------------------
DO $$ DECLARE o jsonb; BEGIN
  PERFORM t_reset();
  -- S9 the ₹9 item never counts toward ₹250; the coupon ignores it.
  o := t_price('c1', jsonb_build_array(t_i('atta', 4, '1 kg'), t_i('salt', 1)));
  PERFORM t_eq('S9 below 250 without the ₹9 item', t_rows(o), 'Atta (1 kg) 60x4 | Salt 1kg 30x1');
  o := t_price('c1', jsonb_build_array(t_i('rice', 1), t_i('salt', 1)), 'PCT10');
  -- 10% of the regular 300 only = 30; 300 + 9 - 30 + 50 delivery.
  PERFORM t_eq('S9 coupon on regular units', trim_scale((o->'result'->>'discount_amount')::numeric), 30::numeric);
  PERFORM t_eq('S9 total', t_total(o), 329::numeric);
  -- S10 prices sent by the browser are ignored.
  o := t_price('c1', jsonb_build_array(t_i('rice', 1) || '{"price": 1, "offer_price": 1, "unit_price": 1}', t_i('salt', 1) || '{"offer_price": 0}'));
  PERFORM t_eq('S10 browser prices ignored', t_rows(o), 'Rice 5kg 300x1 | Salt 1kg 9x1*');
  -- S11 master switch off: normal prices whatever the cart asks for.
  UPDATE platform_settings SET value = '{"enabled": false}' WHERE key = 'offers_settings';
  PERFORM t_eq('S11 off', t_rows(t_price('c1', jsonb_build_array(t_i('rice', 1), t_i('salt', 1)))), 'Rice 5kg 300x1 | Salt 1kg 30x1');
  RAISE NOTICE 'S9-S11 ok (threshold excludes ₹9 items, coupon on regular units, browser prices ignored, switch off)';
END $$;

-- ---------------------------------------------------------------------------
-- Customer read APIs
-- ---------------------------------------------------------------------------
DO $$ DECLARE p jsonb; v_orders integer; v_locks integer; v_stock jsonb; BEGIN
  PERFORM t_reset();
  v_orders := (SELECT count(*) FROM orders); v_locks := (SELECT count(*) FROM offer_quote_locks);
  v_stock := (SELECT jsonb_object_agg(id, stock_quantity) FROM products);
  -- S12 below the minimum: shortfall counts regular items only.
  p := t_cart_preview('c1', jsonb_build_array(t_i('atta', 4, '1 kg'), t_i('salt', 1)));
  PERFORM t_eq('S12 enabled', p->>'enabled', 'true');
  PERFORM t_eq('S12 no offer lines', jsonb_array_length(p->'lines'), 0);
  PERFORM t_eq('S12 unlock listed', p->'unlocks'->0->>'unlocked', 'false');
  PERFORM t_eq('S12 qualifying', trim_scale((p->'unlocks'->0->>'qualifying_total')::numeric), 240::numeric);
  PERFORM t_eq('S12 shortfall', trim_scale((p->'unlocks'->0->>'shortfall')::numeric), 10::numeric);
  -- Adding the shortfall really unlocks it (checked by the real checkout).
  PERFORM t_eq('S12 shortfall is enough', t_rows(t_price('c1', jsonb_build_array(t_i('atta', 4, '1 kg'), t_i('salt', 2)))), 'Atta (1 kg) 60x4 | Salt 1kg 9x1* | Salt 1kg 30x1');
  -- S13 above: unlocked, savings and subtotal match the checkout.
  p := t_cart_preview('c1', jsonb_build_array(t_i('rice', 1), t_i('salt', 1)));
  PERFORM t_eq('S13 unlocked', p->'unlocks'->0->>'unlocked', 'true');
  PERFORM t_eq('S13 savings', trim_scale((p->>'savings')::numeric), 21::numeric);
  PERFORM t_eq('S13 subtotal', trim_scale((p->>'subtotal')::numeric), 309::numeric);
  PERFORM t_eq('S13 regular subtotal', trim_scale((p->>'regular_subtotal')::numeric), 300::numeric);
  PERFORM t_eq('S13 matches checkout', trim_scale((p->>'subtotal')::numeric),
               trim_scale((t_price('c1', jsonb_build_array(t_i('rice', 1), t_i('salt', 1)))->'result'->>'subtotal')::numeric));
  PERFORM t_eq('S13 promo limits', p->'promo', '{"per_order": 1, "per_day": 1, "used_today": 0}'::jsonb);
  -- S14 bad lines are skipped, not trusted.
  p := t_cart_preview('c1', jsonb_build_array(t_i('rice', 1), '{"product_id": "nope", "quantity": 1}'::jsonb,
                      t_i('salt', 1) || '{"quantity": -5}', t_i('salt', 1) || '{"variant_id": "x"}', t_i('oil', 1) || '{"quantity": "1; drop"}'));
  PERFORM t_eq('S14 only rice priced', trim_scale((p->>'subtotal')::numeric), 300::numeric);
  -- S14b a skipped line doesn't shift the cart position of the ₹9 line.
  p := t_cart_preview('c1', jsonb_build_array('{"product_id": "nope", "quantity": 1}'::jsonb, t_i('rice', 1), t_i('salt', 1)));
  PERFORM t_eq('S14b line', p->'lines'->0->>'line', '2');
  PERFORM t_eq('S14b cart line', p->'lines'->0->>'cart_line', '3');
  -- S15 member pricing, audience and the master switch.
  p := t_cart_preview('c2', jsonb_build_array(t_i('ghee', 1), t_i('salt', 1)));
  PERFORM t_eq('S15 member at 240 below 250', p->'unlocks'->0->>'unlocked', 'false');
  PERFORM t_eq('S15 anon', t_cart_preview(NULL, jsonb_build_array(t_i('rice', 1))), '{"enabled": true, "signed_in": false}'::jsonb);
  UPDATE platform_settings SET value = '{"enabled": false}' WHERE key = 'offers_settings';
  PERFORM t_eq('S15 off', t_cart_preview('c1', jsonb_build_array(t_i('rice', 1))), '{"enabled": false}'::jsonb);
  -- S16 nothing is saved or held.
  PERFORM t_eq('S16 orders', (SELECT count(*) FROM orders)::integer, v_orders);
  PERFORM t_eq('S16 snapshots', (SELECT count(*) FROM offer_quote_locks)::integer, v_locks);
  PERFORM t_eq('S16 stock', (SELECT jsonb_object_agg(id, stock_quantity) FROM products), v_stock);
  RAISE NOTICE 'S12-S16 ok (cart preview: progress, shortfall, savings, bad input, member, anon, off, read-only)';
END $$;

DO $$ DECLARE a jsonb; v_b uuid; BEGIN
  PERFORM t_reset(); v_b := t_second_promo();
  PERFORM set_config('test.uid', '', true);
  -- S17 get_active_offers: same gate, plus banner / sold-out / stock flags.
  UPDATE offers SET banner_image_url = 'https://example.com/b.png', total_units_cap = 1 WHERE id = v_b;
  a := get_active_offers();
  PERFORM t_eq('S17 count', jsonb_array_length(a), 2);
  PERFORM t_eq('S17 banner', (SELECT x->>'banner_image_url' FROM jsonb_array_elements(a) x WHERE x->>'id' = v_b::text), 'https://example.com/b.png');
  PERFORM t_eq('S17 not sold out', (SELECT x->>'sold_out' FROM jsonb_array_elements(a) x WHERE x->>'id' = v_b::text), 'false');
  PERFORM t_eq('S17 cap not exposed', (SELECT x ? 'total_units_cap' FROM jsonb_array_elements(a) x WHERE x->>'id' = v_b::text), false);
  PERFORM t_order('c4', jsonb_build_array(t_i('rice', 1), t_i('tea', 1)), '{}', true);
  a := get_active_offers();
  PERFORM t_eq('S17 sold out', (SELECT x->>'sold_out' FROM jsonb_array_elements(a) x WHERE x->>'id' = v_b::text), 'true');
  UPDATE products SET stock_quantity = 0 WHERE slug = 'salt';
  a := get_active_offers();
  PERFORM t_eq('S17 out of stock', (SELECT i->>'in_stock' FROM jsonb_array_elements(a) x, jsonb_array_elements(x->'items') i WHERE i->>'slug' = 'salt'), 'false');
  -- Expiry needs no job: an ended offer drops out on its own.
  UPDATE offers SET ends_at = now() - interval '1 second', starts_at = now() - interval '1 day' WHERE id = v_b;
  PERFORM t_eq('S17 expired', jsonb_array_length(get_active_offers()), 1);
  UPDATE offers SET starts_at = now() + interval '1 hour', ends_at = now() + interval '1 day' WHERE id = v_b;
  PERFORM t_eq('S17 scheduled', jsonb_array_length(get_active_offers()), 1);
  UPDATE platform_settings SET value = '{"enabled": false}' WHERE key = 'offers_settings';
  PERFORM t_eq('S17 off', get_active_offers(), '[]'::jsonb);
  RAISE NOTICE 'S17 ok (active offers: banner, sold out, stock, expiry, schedule, switch off)';
END $$;

-- ---------------------------------------------------------------------------
-- Admin
-- ---------------------------------------------------------------------------
DO $$ DECLARE v_id uuid; s jsonb; v_b uuid; BEGIN
  PERFORM t_reset();
  PERFORM t_as('0a', 'authenticated');
  -- S18 banner saved, kept when an older screen omits it, cleared when empty.
  v_id := admin_save_offer('{"kind": "festival", "name": "Diwali", "starts_at": "2026-11-01T00:00:00+05:30", "ends_at": "2026-11-05T00:00:00+05:30", "banner_image_url": "https://x.supabase.co/storage/v1/object/public/product-images/d.png"}',
                           jsonb_build_array(jsonb_build_object('product_id', (SELECT id FROM products WHERE slug = 'oil'), 'offer_price', 150)));
  PERFORM t_eq('S18 saved', (SELECT banner_image_url FROM offers WHERE id = v_id), 'https://x.supabase.co/storage/v1/object/public/product-images/d.png');
  PERFORM admin_save_offer(jsonb_build_object('id', v_id, 'kind', 'festival', 'name', 'Diwali 2', 'starts_at', '2026-11-01T00:00:00+05:30', 'ends_at', '2026-11-05T00:00:00+05:30'),
                           jsonb_build_array(jsonb_build_object('product_id', (SELECT id FROM products WHERE slug = 'oil'), 'offer_price', 150)));
  PERFORM t_eq('S18 kept', (SELECT banner_image_url FROM offers WHERE id = v_id), 'https://x.supabase.co/storage/v1/object/public/product-images/d.png');
  PERFORM expect_error(format($q$SELECT admin_save_offer('{"id": "%s", "kind": "festival", "name": "D", "starts_at": "2026-11-01T00:00:00Z", "ends_at": "2026-11-05T00:00:00Z", "banner_image_url": "javascript:alert(1)"}', '[]')$q$, v_id),
                       'offers_banner_image_url_valid');
  PERFORM admin_save_offer(jsonb_build_object('id', v_id, 'kind', 'festival', 'name', 'Diwali', 'starts_at', '2026-11-01T00:00:00+05:30', 'ends_at', '2026-11-05T00:00:00+05:30', 'banner_image_url', ''), '[]');
  PERFORM t_eq('S18 cleared', (SELECT banner_image_url FROM offers WHERE id = v_id), NULL::text);

  -- S19 usage stats: completed orders only; savings = normal - offer price.
  RESET ROLE;
  PERFORM t_order('c4', jsonb_build_array(t_i('rice', 1), t_i('salt', 3)), '{}', true);
  PERFORM t_order('c1', jsonb_build_array(t_i('rice', 1), t_i('salt', 1)));  -- not paid: not counted
  PERFORM t_as('0a', 'authenticated');
  s := (SELECT x FROM jsonb_array_elements(admin_offer_stats()) x WHERE x->>'offer_id' = '3b000000-0000-0000-0000-000000000009');
  PERFORM t_eq('S19 stats', s - 'held_units', '{"offer_id": "3b000000-0000-0000-0000-000000000009", "orders": 1, "customers": 1, "units": 1, "revenue": 9, "savings": 21, "units_today": 1}'::jsonb);
  PERFORM t_eq('S19 every offer listed', jsonb_array_length(admin_offer_stats()), (SELECT count(*) FROM offers)::integer);

  -- S20 master switch: only "enabled" changes; other keys kept.
  UPDATE platform_settings SET value = '{"enabled": false, "promo_max_per_order": 1}' WHERE key = 'offers_settings';
  PERFORM t_eq('S20 on', admin_set_offers_enabled(true), '{"enabled": true, "promo_max_per_order": 1}'::jsonb);
  PERFORM t_eq('S20 off', admin_set_offers_enabled(false), '{"enabled": false, "promo_max_per_order": 1}'::jsonb);

  -- S21 non-super-admins and anon can't use the admin functions.
  PERFORM t_as('c2', 'authenticated');
  PERFORM expect_error('SELECT admin_offer_stats()', 'Only a super admin');
  PERFORM expect_error('SELECT admin_set_offers_enabled(true)', 'Only a super admin');
  PERFORM expect_error($q$SELECT admin_save_offer('{"kind": "festival"}', '[]')$q$, 'Only a super admin');
  PERFORM t_eq('S21 switch unchanged', (SELECT value->>'enabled' FROM platform_settings WHERE key = 'offers_settings'), 'false');
  SET LOCAL ROLE authenticated;
  PERFORM expect_error('SELECT offers_promo_limits()', 'permission denied');
  PERFORM expect_error($q$SELECT offers_promo_units_today('00000000-0000-0000-0000-0000000000c1')$q$, 'permission denied');
  PERFORM expect_error($q$SELECT offers_lock_customer('00000000-0000-0000-0000-0000000000c1')$q$, 'permission denied');
  PERFORM expect_error($q$SELECT offers_allocate('00000000-0000-0000-0000-0000000000c1', '[]', false)$q$, 'permission denied');
  PERFORM expect_error($q$SELECT offers_honour_quote('00000000-0000-0000-0000-0000000000c1', gen_random_uuid())$q$, 'permission denied');
  RESET ROLE;
  SET LOCAL ROLE anon;
  PERFORM expect_error('SELECT admin_offer_stats()', 'permission denied');
  PERFORM expect_error('SELECT admin_set_offers_enabled(true)', 'permission denied');
  PERFORM expect_error($q$SELECT get_cart_offer_preview('[]')$q$, 'permission denied');
  RESET ROLE;
  RAISE NOTICE 'S18-S21 ok (banner, usage stats, master switch, access rules)';
END $$;

-- Leave the database as shipped: switch off, no test data.
DO $$ BEGIN
  PERFORM t_reset();
  DELETE FROM offer_items; DELETE FROM offers; DELETE FROM orders; DELETE FROM offer_quote_locks;
  UPDATE platform_settings SET value = '{"enabled": false}' WHERE key = 'offers_settings';
END $$;
