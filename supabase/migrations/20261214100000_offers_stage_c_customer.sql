-- Offers & Promotions, Stage C: business rules, admin reporting and the
-- customer read APIs. OFF BY DEFAULT (offers_settings.enabled stays as it is).
--
-- Builds on 20261103200000_offers_stage_a.sql and
-- 20261104100000_offers_stage_b_pricing.sql. Does NOT replace
-- place_order_atomic, quote_checkout or place_paid_order (their Stage B
-- bodies and hashes stay as they are). Changes, all additive:
--
--   1. ₹9 (cart_unlock) rules across ALL ₹9 offers, not just per offer:
--        * at most promo_max_per_order ₹9 units in one order       (default 1)
--        * at most promo_max_per_customer_per_day ₹9 units per
--          customer per IST day, over every ₹9 offer               (default 1)
--      Both are optional keys of platform_settings.offers_settings; a missing
--      key means 1. This migration does not write that row.
--      Enforced in offers_allocate (live pricing) and re-checked in
--      offers_honour_quote (after a Razorpay payment), so the browser can't
--      get round them.
--   2. One checkout per customer at a time through the offer pricing path
--      (transaction-scoped advisory lock), so two parallel orders by the same
--      customer can't each take "today's" ₹9 item.
--   3. offers.banner_image_url (nullable) for festival / deal artwork;
--      admin_save_offer saves it only when the key is sent, so an older admin
--      screen can't wipe it.
--   4. get_active_offers: same gate (master switch) and shape, plus banner,
--      per-customer limit, sold-out and in-stock flags.
--   5. get_cart_offer_preview(items): the signed-in customer's cart priced by
--      the server (no writes) for the cart progress bar and badges.
--   6. admin_offer_stats(): usage per offer for the admin page (Super Admin).
--   7. admin_set_offers_enabled(bool): the master switch (Super Admin), so the
--      admin page can switch customer offers on/off. Nothing here switches it.

BEGIN;

DO $$
BEGIN
  IF to_regclass('public.offers') IS NULL OR to_regclass('public.offer_items') IS NULL THEN
    RAISE EXCEPTION 'offers / offer_items missing; apply 20261103200000_offers_stage_a.sql first';
  END IF;
  IF to_regclass('public.offer_quote_locks') IS NULL
     OR to_regprocedure('public.offers_allocate(uuid, jsonb, boolean)') IS NULL
     OR to_regprocedure('public.offers_honour_quote(uuid, uuid)') IS NULL
     OR to_regprocedure('public.offers_units_used(uuid, uuid, date)') IS NULL THEN
    RAISE EXCEPTION 'Offers Stage B missing; apply 20261104100000_offers_stage_b_pricing.sql first';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                 WHERE table_schema = 'public' AND table_name = 'order_items' AND column_name = 'offer_id') THEN
    RAISE EXCEPTION 'order_items.offer_id missing; apply 20261104100000_offers_stage_b_pricing.sql first';
  END IF;
END $$;

-- ---------------------------------------------------------------------------
-- 3. Banner image
-- ---------------------------------------------------------------------------
ALTER TABLE public.offers ADD COLUMN IF NOT EXISTS banner_image_url text;
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'offers_banner_image_url_valid') THEN
    ALTER TABLE public.offers ADD CONSTRAINT offers_banner_image_url_valid
      CHECK (banner_image_url IS NULL OR (length(banner_image_url) <= 1000 AND banner_image_url ~ '^https://'));
  END IF;
END $$;

-- ---------------------------------------------------------------------------
-- 1. ₹9 settings and usage
-- ---------------------------------------------------------------------------
-- {per_order, per_day} for ₹9 units, from offers_settings (missing = 1).
CREATE OR REPLACE FUNCTION public.offers_promo_limits()
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT jsonb_build_object(
    'per_order', GREATEST(COALESCE(CASE WHEN s.value->>'promo_max_per_order' ~ '^\d{1,4}$' THEN (s.value->>'promo_max_per_order')::integer END, 1), 0),
    'per_day', GREATEST(COALESCE(CASE WHEN s.value->>'promo_max_per_customer_per_day' ~ '^\d{1,4}$' THEN (s.value->>'promo_max_per_customer_per_day')::integer END, 1), 0))
  FROM (SELECT (SELECT value FROM platform_settings WHERE key = 'offers_settings') AS value) s;
$function$;

-- ₹9 units this customer bought today (IST), over every ₹9 offer.
-- Same "used" rule as offers_units_used: completed, not cancelled/returned.
CREATE OR REPLACE FUNCTION public.offers_promo_units_today(p_user_id uuid)
 RETURNS integer
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT COALESCE(sum(oi.quantity), 0)::integer
  FROM order_items oi
  JOIN orders o ON o.id = oi.order_id
  JOIN offers f ON f.id = oi.offer_id AND f.kind = 'cart_unlock'
  WHERE o.user_id = p_user_id
    AND o.payment_status::text = 'completed'
    AND o.status::text NOT IN ('cancelled', 'returned')
    AND (o.created_at AT TIME ZONE 'Asia/Kolkata')::date = (now() AT TIME ZONE 'Asia/Kolkata')::date;
$function$;

-- 2. One offer-priced checkout per customer at a time (released at commit/rollback).
CREATE OR REPLACE FUNCTION public.offers_lock_customer(p_user_id uuid)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT pg_advisory_xact_lock(hashtextextended('ela.offers.customer:' || p_user_id::text, 0));
$function$;

-- ---------------------------------------------------------------------------
-- offers_allocate: the Stage B body plus the lines marked "Stage C".
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.offers_allocate(p_user_id uuid, p_lines jsonb, p_is_member boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_today date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  l_qty integer[]; l_reg numeric[]; l_pid uuid[]; l_vid uuid[];
  c record;
  c_line integer[] := '{}'; c_offer uuid[] := '{}'; c_item uuid[] := '{}'; c_price numeric[] := '{}'; c_kind text[] := '{}';
  a_offer uuid[] := '{}'; a_rem integer[] := '{}'; a_min numeric[] := '{}'; a_kind text[] := '{}';
  v_excluded integer[] := '{}';
  v_left integer[]; v_off_left integer[]; v_used_offers uuid[]; v_alloc_k integer[];
  v_alloc jsonb; v_base numeric; v_drop uuid;
  v_j integer; v_u integer; k integer;
  o offers%ROWTYPE; v_rem integer; v_reserved integer;
  -- Stage C: ₹9 units this order may still take (all ₹9 offers together).
  v_limits jsonb; v_promo_cap integer; v_promo_left integer;
BEGIN
  SELECT array_agg(COALESCE((x->>'quantity')::integer, 0) ORDER BY (x->>'line')::integer),
         array_agg((x->>'regular_price')::numeric ORDER BY (x->>'line')::integer),
         array_agg((x->>'product_id')::uuid ORDER BY (x->>'line')::integer),
         array_agg(NULLIF(x->>'variant_id', '')::uuid ORDER BY (x->>'line')::integer)
    INTO l_qty, l_reg, l_pid, l_vid
  FROM jsonb_array_elements(p_lines) x;
  IF l_qty IS NULL THEN RETURN '[]'::jsonb; END IF;

  -- Every live offer price for every cart line, biggest saving first. For the
  -- same line that is the lowest offer price; across lines of one offer it
  -- gives the limited offer units to the lines that save the customer most.
  FOR c IN
    SELECT l.line, i.offer_id, i.id AS item_id, i.offer_price, f.kind, f.min_cart_value
    FROM jsonb_to_recordset(p_lines) AS l(line integer, product_id uuid, variant_id uuid, regular_price numeric)
    JOIN offer_items i ON i.product_id = l.product_id AND i.variant_id IS NOT DISTINCT FROM l.variant_id AND i.is_active
    JOIN offers f ON f.id = i.offer_id
    JOIN products p ON p.id = i.product_id AND p.is_active
    LEFT JOIN product_variants v ON v.id = i.variant_id
    WHERE f.is_active AND f.starts_at <= now() AND (f.ends_at IS NULL OR f.ends_at > now())
      AND (f.audience = 'all' OR (f.audience = 'members' AND p_is_member) OR (f.audience = 'non_members' AND NOT p_is_member))
      AND (i.variant_id IS NULL OR v.is_active)
      AND i.offer_price > 0 AND i.offer_price < l.regular_price
    ORDER BY l.regular_price - i.offer_price DESC, i.offer_price, l.line, i.id
  LOOP
    c_line := c_line || c.line; c_offer := c_offer || c.offer_id; c_item := c_item || c.item_id;
    c_price := c_price || c.offer_price; c_kind := c_kind || c.kind;
    IF array_position(a_offer, c.offer_id) IS NULL THEN
      a_offer := a_offer || c.offer_id; a_kind := a_kind || c.kind; a_min := a_min || c.min_cart_value;
    END IF;
  END LOOP;
  IF cardinality(c_line) = 0 THEN RETURN '[]'::jsonb; END IF;

  -- Stage C: serialise this customer's offer checkouts, then work out how many
  -- ₹9 units this order may take over all ₹9 offers.
  PERFORM public.offers_lock_customer(p_user_id);
  v_promo_cap := 0;
  IF 'cart_unlock' = ANY (c_kind) THEN
    v_limits := public.offers_promo_limits();
    v_promo_cap := GREATEST(LEAST((v_limits->>'per_order')::integer,
                                  (v_limits->>'per_day')::integer - public.offers_promo_units_today(p_user_id)), 0);
  END IF;

  -- Units each offer may still give this order.
  FOR k IN 1..cardinality(a_offer) LOOP
    SELECT * INTO o FROM offers WHERE id = a_offer[k];
    v_rem := o.max_units_per_order;
    IF o.max_units_per_customer IS NOT NULL THEN
      v_rem := LEAST(v_rem, o.max_units_per_customer
        - public.offers_units_used(o.id, p_user_id, CASE WHEN o.customer_limit_period = 'day' THEN v_today END));
    END IF;
    IF o.total_units_cap IS NOT NULL THEN
      -- Units held by other customers' payments in progress.
      SELECT COALESCE(sum((x->>'units')::integer), 0)::integer INTO v_reserved
      FROM offer_quote_locks q CROSS JOIN LATERAL jsonb_array_elements(q.lines) x
      WHERE q.consumed_at IS NULL AND q.superseded_at IS NULL AND q.reserve_until > now()
        AND q.user_id <> p_user_id AND (x->>'offer_id')::uuid = o.id;
      v_rem := LEAST(v_rem, o.total_units_cap - public.offers_units_used(o.id) - v_reserved);
    END IF;
    a_rem := a_rem || GREATEST(v_rem, 0);
  END LOOP;

  -- Allocate in that order. If a ₹9 offer's minimum isn't reached by the
  -- regular-priced units (highest minimum first), take back its unit on the
  -- most expensive line (that line's price then counts toward the minimum,
  -- and another line may get the ₹9 price instead) and allocate again.
  -- Each round rules out one candidate, so this always ends.
  LOOP
    v_left := l_qty; v_off_left := a_rem; v_alloc := '[]'::jsonb; v_used_offers := '{}'; v_alloc_k := '{}';
    v_promo_left := v_promo_cap;  -- Stage C
    FOR k IN 1..cardinality(c_line) LOOP
      CONTINUE WHEN k = ANY (v_excluded);
      v_j := array_position(a_offer, c_offer[k]);
      v_u := LEAST(v_left[c_line[k]], v_off_left[v_j]);
      IF c_kind[k] = 'cart_unlock' THEN v_u := LEAST(v_u, v_promo_left); END IF;  -- Stage C
      CONTINUE WHEN v_u < 1;
      v_left[c_line[k]] := v_left[c_line[k]] - v_u;
      v_off_left[v_j] := v_off_left[v_j] - v_u;
      IF c_kind[k] = 'cart_unlock' THEN v_promo_left := v_promo_left - v_u; END IF;  -- Stage C
      IF array_position(v_used_offers, c_offer[k]) IS NULL THEN v_used_offers := v_used_offers || c_offer[k]; END IF;
      v_alloc_k := v_alloc_k || k;
      v_alloc := v_alloc || jsonb_build_array(jsonb_build_object(
        'line', c_line[k], 'product_id', l_pid[c_line[k]], 'variant_id', l_vid[c_line[k]],
        'offer_id', c_offer[k], 'offer_item_id', c_item[k], 'kind', c_kind[k],
        'units', v_u, 'unit_price', c_price[k], 'regular_price', l_reg[c_line[k]]));
    END LOOP;

    v_base := 0;
    FOR k IN 1..cardinality(l_qty) LOOP
      v_base := v_base + v_left[k] * l_reg[k];
    END LOOP;

    v_drop := NULL;
    SELECT u.id INTO v_drop
    FROM unnest(a_offer, a_kind, a_min) AS u(id, kind, min_value)
    WHERE u.kind = 'cart_unlock' AND u.id = ANY (v_used_offers) AND u.min_value > v_base
    ORDER BY u.min_value DESC, u.id
    LIMIT 1;
    EXIT WHEN v_drop IS NULL;
    v_excluded := v_excluded || (
      SELECT ak FROM unnest(v_alloc_k) ak
      WHERE c_offer[ak] = v_drop
      ORDER BY l_reg[c_line[ak]] DESC, ak DESC
      LIMIT 1);
  END LOOP;

  RETURN v_alloc;
END;
$function$;

-- ---------------------------------------------------------------------------
-- offers_honour_quote: the Stage B body plus the lines marked "Stage C".
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.offers_honour_quote(p_user_id uuid, p_quote_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  q offer_quote_locks%ROWTYPE; o offers%ROWTYPE; r record; v_reserved integer;
  v_today date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  v_promo_units integer;  -- Stage C
BEGIN
  SELECT * INTO q FROM offer_quote_locks WHERE id = p_quote_id AND user_id = p_user_id FOR UPDATE;
  IF q.id IS NULL THEN RAISE EXCEPTION USING MESSAGE = 'The price check for this payment was not found'; END IF;
  IF q.consumed_at IS NOT NULL THEN RAISE EXCEPTION USING MESSAGE = 'The price check for this payment was already used'; END IF;
  IF q.honour_until < now() THEN RAISE EXCEPTION USING MESSAGE = 'The price check for this payment has expired'; END IF;

  -- Stage C: one offer-priced checkout per customer at a time.
  PERFORM public.offers_lock_customer(p_user_id);

  -- Limits still hold at payment time; time window, on/off and price are NOT
  -- re-checked (the customer already paid that price).
  --  * Per customer: two payments started in parallel can't both use a
  --    once-per-customer offer.
  --  * Total units: units sold + units held by OTHER customers' payments in
  --    progress + this payment must fit. A payment made inside its 30-minute
  --    hold always fits (every other checkout counted the hold). One made
  --    after the hold expired, or after a newer quote replaced it, fits only
  --    if units are still left; otherwise it is refused -> needs_refund.
  --    The offer rows are locked (offers_lock_for_cart), so parallel payments
  --    are checked one after the other and the cap can never be exceeded.
  FOR r IN
    SELECT (x->>'offer_id')::uuid AS offer_id, sum((x->>'units')::integer)::integer AS units
    FROM jsonb_array_elements(q.lines) x GROUP BY 1
  LOOP
    SELECT * INTO o FROM offers WHERE id = r.offer_id;
    CONTINUE WHEN o.id IS NULL;
    IF o.max_units_per_customer IS NOT NULL
       AND public.offers_units_used(o.id, p_user_id, CASE WHEN o.customer_limit_period = 'day' THEN v_today END) + r.units
           > o.max_units_per_customer THEN
      RAISE EXCEPTION USING MESSAGE = 'The offer limit for this customer was already used';
    END IF;
    IF o.total_units_cap IS NOT NULL THEN
      SELECT COALESCE(sum((x->>'units')::integer), 0)::integer INTO v_reserved
      FROM offer_quote_locks q2 CROSS JOIN LATERAL jsonb_array_elements(q2.lines) x
      WHERE q2.id <> q.id AND q2.user_id <> p_user_id
        AND q2.consumed_at IS NULL AND q2.superseded_at IS NULL AND q2.reserve_until > now()
        AND (x->>'offer_id')::uuid = o.id;
      IF public.offers_units_used(o.id) + v_reserved + r.units > o.total_units_cap THEN
        RAISE EXCEPTION USING MESSAGE = 'This offer sold out while you were paying';
      END IF;
    END IF;
  END LOOP;

  -- Stage C: the daily ₹9 allowance over all ₹9 offers still holds (another
  -- order today may have used it while this one was being paid).
  SELECT COALESCE(sum((x->>'units')::integer), 0)::integer INTO v_promo_units
  FROM jsonb_array_elements(q.lines) x WHERE x->>'kind' = 'cart_unlock';
  IF v_promo_units > 0
     AND public.offers_promo_units_today(p_user_id) + v_promo_units > (public.offers_promo_limits()->>'per_day')::integer THEN
    RAISE EXCEPTION USING MESSAGE = 'The ₹9 offer for today was already used';
  END IF;

  RETURN jsonb_build_object('lines', q.lines, 'quoted_total', q.quoted_total);
END;
$function$;

REVOKE ALL ON FUNCTION public.offers_promo_limits() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.offers_promo_units_today(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.offers_lock_customer(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.offers_allocate(uuid, jsonb, boolean) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.offers_honour_quote(uuid, uuid) FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- admin_save_offer: the Stage A body plus banner_image_url (saved only when
-- the key is present, so an older admin screen keeps the current image).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.admin_save_offer(p_offer jsonb, p_items jsonb)
RETURNS uuid
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public
AS $$
DECLARE
  v_id uuid := nullif(p_offer ->> 'id', '')::uuid;
  v_item jsonb;
  v_pos integer := 0;
  v_keep uuid[] := ARRAY[]::uuid[];
  v_item_id uuid;
  v_product uuid;
  v_variant uuid;
  v_has_banner boolean := p_offer ? 'banner_image_url';
  v_banner text := nullif(btrim(coalesce(p_offer ->> 'banner_image_url', '')), '');
BEGIN
  IF auth.uid() IS NULL OR NOT public.has_role(auth.uid(), 'super_admin') THEN
    RAISE EXCEPTION 'Only a super admin can manage offers';
  END IF;
  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' THEN
    RAISE EXCEPTION 'Product list is missing';
  END IF;
  IF jsonb_array_length(p_items) > 200 THEN
    RAISE EXCEPTION 'An offer can have at most 200 products';
  END IF;
  IF coalesce((p_offer ->> 'is_active')::boolean, false) AND jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'Add at least one product before switching the offer on';
  END IF;

  IF v_id IS NULL THEN
    INSERT INTO offers (kind, name, description, starts_at, ends_at, is_active, min_cart_value,
                        max_units_per_order, max_units_per_customer, customer_limit_period, total_units_cap, audience,
                        banner_image_url)
    VALUES (p_offer ->> 'kind', p_offer ->> 'name', p_offer ->> 'description',
            (p_offer ->> 'starts_at')::timestamptz, nullif(p_offer ->> 'ends_at', '')::timestamptz,
            coalesce((p_offer ->> 'is_active')::boolean, false),
            nullif(p_offer ->> 'min_cart_value', '')::numeric,
            coalesce(nullif(p_offer ->> 'max_units_per_order', '')::integer, 1),
            nullif(p_offer ->> 'max_units_per_customer', '')::integer,
            coalesce(nullif(p_offer ->> 'customer_limit_period', ''), 'offer'),
            nullif(p_offer ->> 'total_units_cap', '')::integer,
            coalesce(nullif(p_offer ->> 'audience', ''), 'all'),
            v_banner)
    RETURNING id INTO v_id;
  ELSE
    UPDATE offers SET
      name = p_offer ->> 'name',
      description = p_offer ->> 'description',
      starts_at = (p_offer ->> 'starts_at')::timestamptz,
      ends_at = nullif(p_offer ->> 'ends_at', '')::timestamptz,
      is_active = coalesce((p_offer ->> 'is_active')::boolean, false),
      min_cart_value = nullif(p_offer ->> 'min_cart_value', '')::numeric,
      max_units_per_order = coalesce(nullif(p_offer ->> 'max_units_per_order', '')::integer, 1),
      max_units_per_customer = nullif(p_offer ->> 'max_units_per_customer', '')::integer,
      customer_limit_period = coalesce(nullif(p_offer ->> 'customer_limit_period', ''), 'offer'),
      total_units_cap = nullif(p_offer ->> 'total_units_cap', '')::integer,
      audience = coalesce(nullif(p_offer ->> 'audience', ''), 'all'),
      banner_image_url = CASE WHEN v_has_banner THEN v_banner ELSE banner_image_url END
    WHERE id = v_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Offer not found';
    END IF;
  END IF;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_items) LOOP
    v_pos := v_pos + 1;
    v_product := (v_item ->> 'product_id')::uuid;
    v_variant := nullif(v_item ->> 'variant_id', '')::uuid;
    SELECT id INTO v_item_id FROM offer_items
    WHERE offer_id = v_id AND product_id = v_product AND variant_id IS NOT DISTINCT FROM v_variant;
    IF v_item_id = ANY (v_keep) THEN
      RAISE EXCEPTION 'The same product option is listed twice';
    END IF;
    IF v_item_id IS NULL THEN
      INSERT INTO offer_items (offer_id, product_id, variant_id, offer_price, is_active, display_order)
      VALUES (v_id, v_product, v_variant, (v_item ->> 'offer_price')::numeric,
              coalesce((v_item ->> 'is_active')::boolean, true), v_pos)
      RETURNING id INTO v_item_id;
    ELSE
      UPDATE offer_items
      SET offer_price = (v_item ->> 'offer_price')::numeric,
          is_active = coalesce((v_item ->> 'is_active')::boolean, true),
          display_order = v_pos
      WHERE id = v_item_id;
    END IF;
    v_keep := v_keep || v_item_id;
  END LOOP;

  DELETE FROM offer_items WHERE offer_id = v_id AND NOT (id = ANY (v_keep));
  RETURN v_id;
END;
$$;
REVOKE ALL ON FUNCTION public.admin_save_offer(jsonb, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_save_offer(jsonb, jsonb) TO authenticated;

-- ---------------------------------------------------------------------------
-- 4. get_active_offers: same gate and shape as Stage A, plus display fields.
--    Still [] while the master switch is off. Caps are not exposed, only
--    whether an offer is sold out.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_active_offers()
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT CASE
    WHEN coalesce((SELECT (value ->> 'enabled') = 'true' FROM platform_settings WHERE key = 'offers_settings'), false)
    THEN coalesce((
      SELECT jsonb_agg(o.j ORDER BY o.sort_end NULLS LAST, o.name)
      FROM (
        SELECT f.name, f.ends_at AS sort_end,
               jsonb_build_object(
                 'id', f.id, 'kind', f.kind, 'name', f.name, 'description', f.description,
                 'starts_at', f.starts_at, 'ends_at', f.ends_at,
                 'min_cart_value', f.min_cart_value, 'max_units_per_order', f.max_units_per_order,
                 'max_units_per_customer', f.max_units_per_customer, 'customer_limit_period', f.customer_limit_period,
                 'audience', f.audience, 'banner_image_url', f.banner_image_url,
                 'sold_out', f.total_units_cap IS NOT NULL AND public.offers_units_used(f.id) >= f.total_units_cap,
                 'items', items.list) AS j
        FROM offers f
        CROSS JOIN LATERAL (
          SELECT jsonb_agg(jsonb_build_object(
                   'offer_item_id', i.id, 'product_id', p.id, 'variant_id', v.id,
                   'offer_price', i.offer_price,
                   'product_name', p.name, 'slug', p.slug, 'image', p.images[1],
                   'variant_label', v.label,
                   'price', coalesce(v.price, p.price),
                   'member_price', CASE WHEN v.id IS NOT NULL THEN v.member_price ELSE p.member_price END,
                   'in_stock', coalesce(CASE WHEN v.id IS NOT NULL THEN v.stock_quantity ELSE p.stock_quantity END, 0) > 0)
                 ORDER BY i.display_order, p.name) AS list
          FROM offer_items i
          JOIN products p ON p.id = i.product_id AND p.is_active
          LEFT JOIN product_variants v ON v.id = i.variant_id
          WHERE i.offer_id = f.id AND i.is_active
            AND (i.variant_id IS NULL OR v.is_active)
        ) items
        WHERE f.is_active AND f.starts_at <= now() AND (f.ends_at IS NULL OR f.ends_at > now())
          AND items.list IS NOT NULL
      ) o), '[]'::jsonb)
    ELSE '[]'::jsonb
  END;
$$;
REVOKE ALL ON FUNCTION public.get_active_offers() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_active_offers() TO anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 5. get_cart_offer_preview: the signed-in customer's cart priced by the
--    server for the cart screen. Read-only (no stock, no snapshot, nothing
--    saved). Checkout totals still come from preview_checkout / quote_checkout.
--   p_items [{product_id, variant_id?, quantity}]
--   returns {enabled, signed_in, lines:[allocation + cart_line = 1-based
--            position in p_items], subtotal, regular_subtotal,
--            savings, unlocks:[{offer_id, name, min_cart_value, unlocked,
--            qualifying_total, shortfall}], promo:{per_order, per_day, used_today}}
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_cart_offer_preview(p_items jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_member_price boolean; v_is_member boolean;
  v_item jsonb; v_product products%ROWTYPE; v_variant product_variants%ROWTYPE;
  v_has_variant boolean; v_qty integer; v_price numeric; v_line_no integer := 0;
  v_pos bigint; v_cart_line integer[] := '{}';
  v_lines jsonb := '[]'::jsonb; v_alloc jsonb := '[]'::jsonb;
  v_subtotal numeric := 0; v_offer_total numeric := 0; v_savings numeric := 0; v_reg numeric;
  v_unlocks jsonb := '[]'::jsonb; f record; v_unlocked boolean; v_qualify numeric; v_eligible_max numeric;
  v_limits jsonb;
BEGIN
  IF NOT coalesce((SELECT (value ->> 'enabled') = 'true' FROM platform_settings WHERE key = 'offers_settings'), false) THEN
    RETURN jsonb_build_object('enabled', false);
  END IF;
  IF v_uid IS NULL THEN
    RETURN jsonb_build_object('enabled', true, 'signed_in', false);
  END IF;
  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) > 100 THEN
    RETURN jsonb_build_object('enabled', true, 'signed_in', true, 'error', 'Cart is invalid');
  END IF;

  v_member_price := public.gets_member_price(v_uid);
  v_is_member := public.has_role(v_uid, 'member') OR public.has_role(v_uid, 'founding_member');

  -- Lines at the customer's normal price, exactly as place_order_atomic prices
  -- them. Unavailable lines are left out (checkout reports them).
  FOR v_item, v_pos IN SELECT x, n FROM jsonb_array_elements(p_items) WITH ORDINALITY AS t(x, n) LOOP
    CONTINUE WHEN COALESCE(v_item->>'product_id', '') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
    CONTINUE WHEN COALESCE(v_item->>'variant_id', '') <> ''
                  AND v_item->>'variant_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
    CONTINUE WHEN COALESCE(v_item->>'quantity', '') !~ '^\d{1,4}$';
    v_qty := (v_item->>'quantity')::integer;
    CONTINUE WHEN v_qty < 1 OR v_qty > 1000;
    v_has_variant := NULLIF(v_item->>'variant_id', '') IS NOT NULL;
    v_variant := NULL;
    SELECT * INTO v_product FROM products WHERE id = (v_item->>'product_id')::uuid AND is_active;
    CONTINUE WHEN v_product.id IS NULL;
    IF v_has_variant THEN
      SELECT * INTO v_variant FROM product_variants WHERE id = (v_item->>'variant_id')::uuid AND product_id = v_product.id AND is_active;
      CONTINUE WHEN v_variant.id IS NULL;
      v_price := CASE WHEN v_member_price THEN COALESCE(v_variant.member_price, v_variant.price) ELSE v_variant.price END;
    ELSE
      v_price := CASE WHEN v_member_price THEN COALESCE(v_product.member_price, v_product.price) ELSE v_product.price END;
    END IF;
    v_line_no := v_line_no + 1;
    v_cart_line := v_cart_line || v_pos::integer;
    v_subtotal := v_subtotal + v_price * v_qty;
    v_lines := v_lines || jsonb_build_array(jsonb_build_object(
      'line', v_line_no, 'product_id', v_product.id, 'variant_id', CASE WHEN v_has_variant THEN v_variant.id END,
      'quantity', v_qty, 'regular_price', v_price));
  END LOOP;

  IF v_line_no > 0 THEN
    v_alloc := public.offers_allocate(v_uid, v_lines, v_is_member);
    -- Skipped lines shift the numbering; tell the screen which cart line it is.
    SELECT COALESCE(jsonb_agg(a || jsonb_build_object('cart_line', v_cart_line[(a->>'line')::integer])), '[]'::jsonb)
      INTO v_alloc FROM jsonb_array_elements(v_alloc) a;
  END IF;
  SELECT COALESCE(sum((a->>'units')::integer * (a->>'unit_price')::numeric), 0),
         COALESCE(sum((a->>'units')::integer * ((a->>'regular_price')::numeric - (a->>'unit_price')::numeric)), 0),
         COALESCE(sum((a->>'units')::integer * (a->>'regular_price')::numeric), 0)
    INTO v_offer_total, v_savings, v_reg
  FROM jsonb_array_elements(v_alloc) a;
  -- v_reg = offer units at their normal price; regular subtotal = the rest.
  v_reg := v_subtotal - v_reg;

  -- Progress toward each live ₹9 offer the customer can use. The qualifying
  -- total leaves out one unit of the dearest cart line that offer could
  -- price at ₹9, so "add ₹X more" is never too small.
  FOR f IN
    SELECT o.id, o.name, o.min_cart_value FROM offers o
    WHERE o.kind = 'cart_unlock' AND o.is_active AND o.starts_at <= now() AND (o.ends_at IS NULL OR o.ends_at > now())
      AND (o.audience = 'all' OR (o.audience = 'members' AND v_is_member) OR (o.audience = 'non_members' AND NOT v_is_member))
      AND EXISTS (SELECT 1 FROM offer_items i WHERE i.offer_id = o.id AND i.is_active)
    ORDER BY o.min_cart_value, o.id
  LOOP
    v_unlocked := EXISTS (SELECT 1 FROM jsonb_array_elements(v_alloc) a WHERE (a->>'offer_id')::uuid = f.id);
    v_qualify := v_reg;
    IF NOT v_unlocked THEN
      SELECT max((l->>'regular_price')::numeric) INTO v_eligible_max
      FROM jsonb_array_elements(v_lines) l
      JOIN offer_items i ON i.offer_id = f.id AND i.is_active AND i.product_id = (l->>'product_id')::uuid
                        AND i.variant_id IS NOT DISTINCT FROM NULLIF(l->>'variant_id', '')::uuid
                        AND i.offer_price < (l->>'regular_price')::numeric;
      v_qualify := v_reg - COALESCE(v_eligible_max, 0);
    END IF;
    v_unlocks := v_unlocks || jsonb_build_array(jsonb_build_object(
      'offer_id', f.id, 'name', f.name, 'min_cart_value', f.min_cart_value, 'unlocked', v_unlocked,
      'qualifying_total', GREATEST(v_qualify, 0), 'shortfall', GREATEST(f.min_cart_value - GREATEST(v_qualify, 0), 0)));
  END LOOP;

  v_limits := public.offers_promo_limits();
  RETURN jsonb_build_object(
    'enabled', true, 'signed_in', true,
    'lines', v_alloc,
    'subtotal', v_subtotal - v_savings,
    'regular_subtotal', v_reg,
    'savings', v_savings,
    'unlocks', v_unlocks,
    'promo', v_limits || jsonb_build_object('used_today', public.offers_promo_units_today(v_uid)));
END;
$function$;
REVOKE ALL ON FUNCTION public.get_cart_offer_preview(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_cart_offer_preview(jsonb) TO authenticated;

-- ---------------------------------------------------------------------------
-- 6. admin_offer_stats: usage per offer (Super Admin only). Sold = completed,
--    not cancelled/returned orders (the same rule the limits use).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.admin_offer_stats()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  IF auth.uid() IS NULL OR NOT public.has_role(auth.uid(), 'super_admin') THEN
    RAISE EXCEPTION 'Only a super admin can view offer usage';
  END IF;
  RETURN coalesce((
    SELECT jsonb_agg(jsonb_build_object(
      'offer_id', f.id,
      'orders', coalesce(s.orders, 0),
      'customers', coalesce(s.customers, 0),
      'units', coalesce(s.units, 0),
      'revenue', coalesce(s.revenue, 0),
      'savings', coalesce(s.savings, 0),
      'units_today', coalesce(s.units_today, 0),
      'held_units', coalesce(h.units, 0)))
    FROM offers f
    LEFT JOIN LATERAL (
      SELECT count(DISTINCT o.id) AS orders, count(DISTINCT o.user_id) AS customers,
             sum(oi.quantity) AS units, sum(oi.total_price) AS revenue,
             sum(GREATEST(coalesce(oi.regular_price, oi.product_price) - oi.product_price, 0) * oi.quantity) AS savings,
             sum(oi.quantity) FILTER (WHERE (o.created_at AT TIME ZONE 'Asia/Kolkata')::date = (now() AT TIME ZONE 'Asia/Kolkata')::date) AS units_today
      FROM order_items oi JOIN orders o ON o.id = oi.order_id
      WHERE oi.offer_id = f.id AND o.payment_status::text = 'completed' AND o.status::text NOT IN ('cancelled', 'returned')
    ) s ON true
    LEFT JOIN LATERAL (
      SELECT sum((x->>'units')::integer) AS units
      FROM offer_quote_locks q CROSS JOIN LATERAL jsonb_array_elements(q.lines) x
      WHERE q.consumed_at IS NULL AND q.superseded_at IS NULL AND q.reserve_until > now()
        AND (x->>'offer_id')::uuid = f.id
    ) h ON true), '[]'::jsonb);
END;
$function$;
REVOKE ALL ON FUNCTION public.admin_offer_stats() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_offer_stats() TO authenticated;

-- ---------------------------------------------------------------------------
-- 7. Master switch (Super Admin). Changes only the "enabled" key.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.admin_set_offers_enabled(p_enabled boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE v_value jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT public.has_role(auth.uid(), 'super_admin') THEN
    RAISE EXCEPTION 'Only a super admin can switch offers on or off';
  END IF;
  IF p_enabled IS NULL THEN
    RAISE EXCEPTION 'Choose on or off';
  END IF;
  UPDATE platform_settings
     SET value = jsonb_set(CASE WHEN jsonb_typeof(value) = 'object' THEN value ELSE '{}'::jsonb END, '{enabled}', to_jsonb(p_enabled))
   WHERE key = 'offers_settings'
  RETURNING value INTO v_value;
  IF v_value IS NULL THEN
    INSERT INTO platform_settings (key, value)
    VALUES ('offers_settings', jsonb_build_object('enabled', p_enabled))
    RETURNING value INTO v_value;
  END IF;
  RETURN v_value;
END;
$function$;
REVOKE ALL ON FUNCTION public.admin_set_offers_enabled(boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_set_offers_enabled(boolean) TO authenticated;

COMMIT;
