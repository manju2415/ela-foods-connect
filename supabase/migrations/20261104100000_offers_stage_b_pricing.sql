-- Offers & Promotions, Stage B: server-side offer pricing. OFF BY DEFAULT.
--
-- Design: PHASE2_OFFERS_PROMOTIONS_PLAN.md §2.2 (Stage B). Builds on
-- 20261103200000_offers_stage_a.sql (offers, offer_items, offers_settings).
--
-- When does offer pricing run? Only when BOTH:
--   * platform_settings.offers_settings.enabled = true  (created false), and
--   * the checkout asks for it: shipping_address.apply_offers = true
--     (no app build sends this yet; Stage C will, only while the switch is on).
-- Otherwise place_order_atomic prices exactly as before (same totals, same
-- order rows). Old app builds and guest checkout (place-guest-order) never
-- send apply_offers, so they are untouched.
--
-- Rules (decisions D1–D5, D8–D10 in the plan):
--   * One offer per unit; the lowest valid price wins; an offer price is only
--     used when it is below the customer's normal price (member/registration
--     rules unchanged).
--   * Limits per offer: units per order, per customer (per offer or per IST
--     day), and total units. Units used = completed, non-cancelled,
--     non-returned orders, so a cancel/return gives the allowance back.
--   * ₹9 (cart_unlock): the minimum cart value is measured on the regular-
--     priced units only (promotional units never count), before any coupon.
--   * Coupons: minimum and discount are worked out on regular-priced units
--     only, so a coupon never discounts an offer unit.
--   * Free delivery: the threshold uses regular-priced units only.
--   * Extra units above a limit are charged at the normal price (the line is
--     split into an offer row and a regular row in order_items).
--
-- Razorpay (payment-first) safety:
--   quote_checkout stores the exact pricing decision in offer_quote_locks
--   (server-only table) and returns offer_quote_id; razorpay-create-order puts
--   that id into the stored checkout_payload. After payment, place_paid_order
--   -> place_order_atomic (service role + 'rzp:' key) re-applies THAT decision
--   (even if the offer ended, was switched off or changed price meanwhile),
--   re-checks real stock, the per-customer limit and the total-units cap, and
--   refuses the order unless the total equals the quoted (= charged) amount;
--   a refusal is marked needs_refund by settlePayment, as today. A snapshot is
--   used at most once. Units in a fresh snapshot (30 min) are held against
--   total caps, so a payment inside its hold always fits; a later payment fits
--   only if units are still left. Offer rows are locked, so neither parallel
--   checkouts nor parallel payments can oversell an offer.
--
-- Additive: three nullable order_items columns (existing rows stay NULL), one
-- new table, helper functions, and new bodies for place_order_atomic and
-- quote_checkout (guarded: the migration refuses to run if the live bodies are
-- not the ones it was written against). place_paid_order, the Razorpay calls,
-- settlePayment, webhook, sweep, refunds, guest checkout, coupons, wallets,
-- referrals, Express Delivery and order notifications are not changed.

BEGIN;

DO $$
DECLARE
  v_src text;
BEGIN
  IF to_regclass('public.offers') IS NULL OR to_regclass('public.offer_items') IS NULL THEN
    RAISE EXCEPTION 'offers / offer_items missing; apply 20261103200000_offers_stage_a.sql first';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM platform_settings WHERE key = 'offers_settings') THEN
    RAISE EXCEPTION 'offers_settings missing; apply 20261103200000_offers_stage_a.sql first';
  END IF;

  SELECT p.prosrc INTO v_src
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public' AND p.proname = 'place_order_atomic'
    AND pg_get_function_identity_arguments(p.oid) = 'p_user_id uuid, p_items jsonb, p_shipping_address jsonb, p_fulfillment_type text, p_pickup_store_id uuid, p_coupon_code text, p_use_wallet boolean, p_payment_method text, p_preferred_delivery_date date, p_preferred_delivery_slot_id uuid, p_idempotency_key text';
  IF v_src IS NULL THEN
    RAISE EXCEPTION 'place_order_atomic not found; offers Stage B not applied';
  END IF;
  -- 97e95… = 20261101000000_express_delivery.sql; the second hash is this migration's own body.
  IF md5(regexp_replace(v_src, '\s+', '', 'g')) NOT IN ('97e95eac6e55a60ffbed538944aac9f9', '00804a1a2d3ffae8725e1dbde961c635') THEN
    RAISE EXCEPTION 'place_order_atomic differs from 20261101000000_express_delivery.sql; not replacing it';
  END IF;

  SELECT p.prosrc INTO v_src
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public' AND p.proname = 'quote_checkout'
    AND pg_get_function_identity_arguments(p.oid) = 'p_user_id uuid, p_items jsonb, p_shipping_address jsonb, p_fulfillment_type text, p_pickup_store_id uuid, p_coupon_code text, p_use_wallet boolean, p_preferred_delivery_date date, p_preferred_delivery_slot_id uuid';
  IF v_src IS NULL THEN
    RAISE EXCEPTION 'quote_checkout not found; offers Stage B not applied';
  END IF;
  -- First hash = drizzle/migrations/0001_payment_first_member_checkout.sql; second = this migration.
  IF md5(regexp_replace(v_src, '\s+', '', 'g')) NOT IN ('03e34cca884c7c1f3e3c2e617ecddd62', '404c81a27249795c24862a1c2ce16675') THEN
    RAISE EXCEPTION 'quote_checkout differs from drizzle/migrations/0001_payment_first_member_checkout.sql; not replacing it';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'place_paid_order'
      AND p.prosrc ILIKE '%place_order_atomic(%' AND p.prosrc ILIKE '%rzp:%'
  ) THEN
    RAISE EXCEPTION 'place_paid_order does not call place_order_atomic with an rzp: key; offers Stage B not applied';
  END IF;
END $$;

-- ---------------------------------------------------------------------------
-- order_items: which offer priced a row (NULL = normal price, as for every
-- existing row). Deleting an offer never touches past orders.
-- ---------------------------------------------------------------------------
ALTER TABLE public.order_items
  ADD COLUMN IF NOT EXISTS offer_id uuid REFERENCES public.offers(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS offer_item_id uuid REFERENCES public.offer_items(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS regular_price numeric;
CREATE INDEX IF NOT EXISTS order_items_offer_id_idx ON public.order_items (offer_id) WHERE offer_id IS NOT NULL;

-- Customers may still insert items into their own unpaid orders (existing
-- policy); they can never mark a row as an offer row. Only place_order_atomic
-- (table owner), the service role and the SQL editor set these columns.
CREATE OR REPLACE FUNCTION public.protect_order_item_offer_columns()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF current_user IN ('anon', 'authenticated') THEN
    IF TG_OP = 'INSERT' THEN
      NEW.offer_id := NULL; NEW.offer_item_id := NULL; NEW.regular_price := NULL;
    ELSE
      NEW.offer_id := OLD.offer_id; NEW.offer_item_id := OLD.offer_item_id; NEW.regular_price := OLD.regular_price;
    END IF;
  END IF;
  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS protect_order_item_offer_columns_trg ON public.order_items;
CREATE TRIGGER protect_order_item_offer_columns_trg
BEFORE INSERT OR UPDATE OF offer_id, offer_item_id, regular_price ON public.order_items
FOR EACH ROW EXECUTE FUNCTION public.protect_order_item_offer_columns();

-- ---------------------------------------------------------------------------
-- Quote snapshots: the offer decision behind one online payment.
--   lines         [{line, product_id, variant_id, offer_id, offer_item_id, kind,
--                   units, unit_price, regular_price}]  (may be empty)
--   quoted_total  the amount Razorpay is asked to charge
--   reserve_until units count against total caps until then (30 min)
--   honour_until  a payment after this is not matched (24 h) -> needs_refund
-- Server-only: no policies, no grants to anon/authenticated.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.offer_quote_locks (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL,
  lines jsonb NOT NULL DEFAULT '[]'::jsonb CHECK (jsonb_typeof(lines) = 'array'),
  quoted_total numeric NOT NULL CHECK (quoted_total >= 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  reserve_until timestamptz NOT NULL,
  honour_until timestamptz NOT NULL,
  superseded_at timestamptz,
  consumed_at timestamptz,
  consumed_order_id uuid REFERENCES public.orders(id) ON DELETE SET NULL
);
CREATE INDEX IF NOT EXISTS offer_quote_locks_reserving_idx
  ON public.offer_quote_locks (reserve_until) WHERE consumed_at IS NULL AND superseded_at IS NULL;
CREATE INDEX IF NOT EXISTS offer_quote_locks_user_idx ON public.offer_quote_locks (user_id, created_at DESC);
ALTER TABLE public.offer_quote_locks ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.offer_quote_locks FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- Helpers (internal; called by the SECURITY DEFINER checkout functions).
-- ---------------------------------------------------------------------------

-- Master switch on AND the checkout asked for offers.
CREATE OR REPLACE FUNCTION public.offers_requested(p_shipping_address jsonb)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT COALESCE(p_shipping_address->>'apply_offers', '') = 'true'
     AND COALESCE((SELECT value->>'enabled' FROM platform_settings WHERE key = 'offers_settings'), '') = 'true';
$function$;

-- Locks every offer that lists a product in the cart, in id order. Always
-- taken before any product row, so checkouts can't deadlock each other.
CREATE OR REPLACE FUNCTION public.offers_lock_for_cart(p_items jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  PERFORM f.id FROM offers f
  WHERE f.id IN (
    SELECT i.offer_id FROM offer_items i
    WHERE i.product_id IN (
      SELECT (x->>'product_id')::uuid FROM jsonb_array_elements(p_items) x
      WHERE COALESCE(x->>'product_id', '') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'))
  ORDER BY f.id
  FOR UPDATE OF f;
END;
$function$;

-- Offer units already sold: completed, not cancelled/returned orders.
-- p_user_id NULL = everyone; p_day = that IST day only.
CREATE OR REPLACE FUNCTION public.offers_units_used(p_offer_id uuid, p_user_id uuid DEFAULT NULL, p_day date DEFAULT NULL)
 RETURNS integer
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT COALESCE(sum(oi.quantity), 0)::integer
  FROM order_items oi
  JOIN orders o ON o.id = oi.order_id
  WHERE oi.offer_id = p_offer_id
    AND o.payment_status::text = 'completed'
    AND o.status::text NOT IN ('cancelled', 'returned')
    AND (p_user_id IS NULL OR o.user_id = p_user_id)
    AND (p_day IS NULL OR (o.created_at AT TIME ZONE 'Asia/Kolkata')::date = p_day);
$function$;

-- Live pricing: which cart units get which offer.
--   p_lines [{line (1..n), product_id, variant_id, quantity, regular_price}]
--   returns [{line, product_id, variant_id, offer_id, offer_item_id, kind,
--             units, unit_price, regular_price}]
-- Callers must hold offers_lock_for_cart for the same cart.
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
    FOR k IN 1..cardinality(c_line) LOOP
      CONTINUE WHEN k = ANY (v_excluded);
      v_j := array_position(a_offer, c_offer[k]);
      v_u := LEAST(v_left[c_line[k]], v_off_left[v_j]);
      CONTINUE WHEN v_u < 1;
      v_left[c_line[k]] := v_left[c_line[k]] - v_u;
      v_off_left[v_j] := v_off_left[v_j] - v_u;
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

-- Paid path: the snapshot taken when the Razorpay order was created.
-- Returns {lines, quoted_total}; raises if it can't be used, so the payment
-- goes to needs_refund instead of a wrongly priced order.
-- Callers must hold offers_lock_for_cart for the same cart.
CREATE OR REPLACE FUNCTION public.offers_honour_quote(p_user_id uuid, p_quote_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  q offer_quote_locks%ROWTYPE; o offers%ROWTYPE; r record; v_reserved integer;
  v_today date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
BEGIN
  SELECT * INTO q FROM offer_quote_locks WHERE id = p_quote_id AND user_id = p_user_id FOR UPDATE;
  IF q.id IS NULL THEN RAISE EXCEPTION USING MESSAGE = 'The price check for this payment was not found'; END IF;
  IF q.consumed_at IS NOT NULL THEN RAISE EXCEPTION USING MESSAGE = 'The price check for this payment was already used'; END IF;
  IF q.honour_until < now() THEN RAISE EXCEPTION USING MESSAGE = 'The price check for this payment has expired'; END IF;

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

  RETURN jsonb_build_object('lines', q.lines, 'quoted_total', q.quoted_total);
END;
$function$;

REVOKE ALL ON FUNCTION public.offers_requested(jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.offers_lock_for_cart(jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.offers_units_used(uuid, uuid, date) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.offers_allocate(uuid, jsonb, boolean) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.offers_honour_quote(uuid, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.protect_order_item_offer_columns() FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- place_order_atomic: unchanged from 20261101000000_express_delivery.sql
-- except for the lines marked "Offers". With offer mode off, v_reg_base equals
-- v_subtotal, the rebuild block is skipped, the new order_items columns stay
-- NULL and the result has no extra keys, so totals and rows are identical.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.place_order_atomic(p_user_id uuid, p_items jsonb, p_shipping_address jsonb, p_fulfillment_type text DEFAULT 'delivery'::text, p_pickup_store_id uuid DEFAULT NULL::uuid, p_coupon_code text DEFAULT NULL::text, p_use_wallet boolean DEFAULT false, p_payment_method text DEFAULT 'online'::text, p_preferred_delivery_date date DEFAULT NULL::date, p_preferred_delivery_slot_id uuid DEFAULT NULL::uuid, p_idempotency_key text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_claim_role text := coalesce(
    nullif(current_setting('request.jwt.claim.role', true), ''),
    nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role'
  );
  v_item jsonb; v_product products%ROWTYPE; v_variant product_variants%ROWTYPE;
  v_qty integer; v_price numeric; v_name text; v_subtotal numeric := 0;
  v_discount numeric := 0; v_shipping numeric := 0; v_total numeric; v_wallet_used numeric := 0;
  v_purchase numeric := 0; v_withdrawable numeric := 0; v_use_purchase numeric := 0; v_use_withdrawable numeric := 0;
  v_order_id uuid; v_order_number text; v_order_items jsonb := '[]'::jsonb; v_coupon coupons%ROWTYPE;
  v_shipping_settings jsonb; v_inventory integer; v_existing orders%ROWTYPE;
  v_is_member boolean; v_prior_orders integer; v_has_variant boolean; v_member_price boolean;
  v_is_express boolean := COALESCE(p_shipping_address->>'delivery_type', '') = 'express';
  v_express jsonb; v_delivery_date date := p_preferred_delivery_date; v_delivery_slot_id uuid := p_preferred_delivery_slot_id;
  -- Offers
  v_offer_mode text; v_quote_id uuid; v_quote jsonb; v_lines jsonb := '[]'::jsonb; v_line_no integer := 0;
  v_alloc jsonb := '[]'::jsonb; v_line jsonb; v_a jsonb; v_left integer; v_reg_base numeric; v_offer_savings numeric := 0;
BEGIN
  IF p_user_id IS NULL OR (coalesce(v_claim_role, 'anon') <> 'service_role' AND (v_uid IS NULL OR v_uid <> p_user_id)) THEN
    RETURN jsonb_build_object('success',false,'error','Not authorized');
  END IF;
  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 OR jsonb_array_length(p_items) > 100 THEN
    RETURN jsonb_build_object('success',false,'error','Cart is empty or invalid');
  END IF;
  IF p_fulfillment_type NOT IN ('delivery','store_pickup') THEN
    RETURN jsonb_build_object('success',false,'error','Invalid fulfillment method');
  END IF;
  IF p_payment_method IS NOT NULL AND p_payment_method <> 'online' THEN
    RETURN jsonb_build_object('success',false,'error','Cash on delivery is no longer available. Please pay online or use wallet credit.','code','COD_DISABLED');
  END IF;
  IF p_fulfillment_type = 'store_pickup' AND p_pickup_store_id IS NULL THEN
    RETURN jsonb_build_object('success',false,'error','Pickup store is required');
  END IF;
  IF p_fulfillment_type = 'delivery' AND COALESCE(p_shipping_address->>'address_line1','') = '' THEN
    RETURN jsonb_build_object('success',false,'error','Delivery address is required');
  END IF;
  IF p_idempotency_key IS NOT NULL THEN
    SELECT * INTO v_existing FROM orders WHERE user_id=p_user_id AND idempotency_key=p_idempotency_key;
    IF v_existing.id IS NOT NULL THEN RETURN jsonb_build_object('success',true,'order_id',v_existing.id,'order_number',v_existing.order_number,'total_amount',v_existing.total_amount,'wallet_used',v_existing.wallet_amount_used,'existing',true); END IF;
  END IF;
  -- Express: checked on the server for the quote and for wallet-only orders.
  -- A paid order (service role, keyed rzp:<payment_id>) was checked when it was
  -- quoted, so it is never turned away after the money has been taken.
  IF v_is_express THEN
    IF p_fulfillment_type <> 'delivery' THEN
      RETURN jsonb_build_object('success',false,'error','Express Delivery is only for home delivery.','code','EXPRESS_UNAVAILABLE');
    END IF;
    IF NOT (coalesce(v_claim_role, 'anon') = 'service_role' AND coalesce(p_idempotency_key, '') LIKE 'rzp:%') THEN
      v_express := public.express_delivery_quote(
        CASE WHEN jsonb_typeof(p_shipping_address->'latitude') = 'number' THEN (p_shipping_address->>'latitude')::double precision END,
        CASE WHEN jsonb_typeof(p_shipping_address->'longitude') = 'number' THEN (p_shipping_address->>'longitude')::double precision END,
        ARRAY(SELECT (x->>'product_id')::uuid FROM jsonb_array_elements(p_items) x)
      );
      IF NOT COALESCE((v_express->>'eligible')::boolean, false) THEN
        RETURN jsonb_build_object('success',false,'error',v_express->>'reason','code','EXPRESS_UNAVAILABLE');
      END IF;
      v_delivery_date := (v_express->>'delivery_date')::date;
    END IF;
    v_delivery_slot_id := NULL;
  END IF;
  -- Offers: a paid order (service role, keyed rzp:<payment_id>) carrying the
  -- server's offer_quote_id re-applies that snapshot; otherwise offers are
  -- priced live only when switched on and asked for. Offer rows are locked
  -- before any product row (same order everywhere, so no deadlocks).
  IF coalesce(v_claim_role, 'anon') = 'service_role' AND coalesce(p_idempotency_key, '') LIKE 'rzp:%'
     AND COALESCE(p_shipping_address->>'offer_quote_id', '') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    v_offer_mode := 'honour';
    v_quote_id := (p_shipping_address->>'offer_quote_id')::uuid;
  ELSIF public.offers_requested(p_shipping_address) THEN
    v_offer_mode := 'live';
  END IF;
  IF v_offer_mode IS NOT NULL THEN
    PERFORM public.offers_lock_for_cart(p_items);
  END IF;
  v_member_price := public.gets_member_price(p_user_id);
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_items) LOOP
    v_variant := NULL;
    v_has_variant := NULLIF(v_item->>'variant_id','') IS NOT NULL;
    v_qty := COALESCE((v_item->>'quantity')::integer,0);
    IF v_qty < 1 OR v_qty > 1000 THEN RAISE EXCEPTION USING MESSAGE='Invalid item quantity'; END IF;
    SELECT * INTO v_product FROM products WHERE id=(v_item->>'product_id')::uuid AND is_active=true FOR UPDATE;
    IF v_product.id IS NULL THEN RAISE EXCEPTION USING MESSAGE='A product is unavailable'; END IF;
    IF v_has_variant THEN
      SELECT * INTO v_variant FROM product_variants WHERE id=(v_item->>'variant_id')::uuid AND product_id=v_product.id AND is_active=true FOR UPDATE;
      IF v_variant.id IS NULL THEN RAISE EXCEPTION USING MESSAGE=v_product.name || ' selected option is unavailable'; END IF;
    END IF;
    IF p_fulfillment_type='store_pickup' THEN
      SELECT stock_quantity INTO v_inventory FROM store_inventory WHERE store_id=p_pickup_store_id AND product_id=v_product.id FOR UPDATE;
      IF v_inventory IS NULL THEN
        -- No store-specific stock has ever been recorded for this product at
        -- this store; fall back to the central pool (variant-aware, same as
        -- the delivery branches below) rather than treating an absent row
        -- as zero stock.
        IF v_has_variant THEN
          IF v_variant.stock_quantity < v_qty THEN RAISE EXCEPTION USING MESSAGE=v_product.name || ' selected option is out of stock'; END IF;
          UPDATE product_variants SET stock_quantity=stock_quantity-v_qty WHERE id=v_variant.id;
        ELSE
          IF v_product.stock_quantity < v_qty THEN RAISE EXCEPTION USING MESSAGE=v_product.name || ' has only ' || v_product.stock_quantity || ' available'; END IF;
          UPDATE products SET stock_quantity=stock_quantity-v_qty WHERE id=v_product.id;
        END IF;
      ELSE
        IF v_inventory < v_qty THEN RAISE EXCEPTION USING MESSAGE=v_product.name || ' has only ' || v_inventory || ' available'; END IF;
        UPDATE store_inventory SET stock_quantity=stock_quantity-v_qty WHERE store_id=p_pickup_store_id AND product_id=v_product.id;
      END IF;
    ELSIF v_has_variant THEN
      IF v_variant.stock_quantity < v_qty THEN RAISE EXCEPTION USING MESSAGE=v_product.name || ' selected option is out of stock'; END IF;
      UPDATE product_variants SET stock_quantity=stock_quantity-v_qty WHERE id=v_variant.id;
    ELSE
      IF v_product.stock_quantity < v_qty THEN RAISE EXCEPTION USING MESSAGE=v_product.name || ' has only ' || v_product.stock_quantity || ' available'; END IF;
      UPDATE products SET stock_quantity=stock_quantity-v_qty WHERE id=v_product.id;
    END IF;
    IF v_has_variant THEN
      v_price := CASE WHEN v_member_price THEN COALESCE(v_variant.member_price,v_variant.price) ELSE v_variant.price END;
      v_name := v_product.name || ' (' || v_variant.label || ')';
    ELSE
      v_price := CASE WHEN v_member_price THEN COALESCE(v_product.member_price,v_product.price) ELSE v_product.price END;
      v_name := v_product.name;
    END IF;
    v_subtotal := v_subtotal + v_price*v_qty;
    v_order_items := v_order_items || jsonb_build_array(jsonb_build_object('product_id',v_product.id,'variant_id',NULLIF(v_item->>'variant_id','')::uuid,'variant_label',CASE WHEN v_has_variant THEN v_variant.label ELSE NULL END,'product_name',v_name,'product_price',v_price,'quantity',v_qty,'total_price',v_price*v_qty));
    -- Offers: the line at its normal price, for the offer pass below.
    v_line_no := v_line_no + 1;
    v_lines := v_lines || jsonb_build_array(jsonb_build_object('line',v_line_no,'product_id',v_product.id,'variant_id',CASE WHEN v_has_variant THEN v_variant.id END,'variant_label',CASE WHEN v_has_variant THEN v_variant.label END,'product_name',v_name,'quantity',v_qty,'regular_price',v_price));
  END LOOP;
  -- Offers: price promotional units; split lines into offer and regular rows.
  -- v_reg_base = regular-priced units only (coupon and free-delivery base).
  v_reg_base := v_subtotal;
  IF v_offer_mode IS NOT NULL THEN
    IF v_offer_mode = 'honour' THEN
      v_quote := public.offers_honour_quote(p_user_id, v_quote_id);
      v_alloc := v_quote->'lines';
    ELSE
      v_alloc := public.offers_allocate(p_user_id, v_lines, public.has_role(p_user_id,'member') OR public.has_role(p_user_id,'founding_member'));
    END IF;
    IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_alloc) a WHERE COALESCE((a->>'line')::integer, 0) NOT BETWEEN 1 AND v_line_no) THEN
      RAISE EXCEPTION USING MESSAGE='The cart changed after the price check';
    END IF;
    v_order_items := '[]'::jsonb; v_subtotal := 0; v_reg_base := 0;
    FOR v_line IN SELECT * FROM jsonb_array_elements(v_lines) LOOP
      v_left := (v_line->>'quantity')::integer;
      FOR v_a IN SELECT a FROM jsonb_array_elements(v_alloc) a WHERE (a->>'line')::integer = (v_line->>'line')::integer LOOP
        IF (v_a->>'product_id')::uuid IS DISTINCT FROM (v_line->>'product_id')::uuid
           OR NULLIF(v_a->>'variant_id','')::uuid IS DISTINCT FROM NULLIF(v_line->>'variant_id','')::uuid
           OR COALESCE((v_a->>'units')::integer, 0) < 1 OR COALESCE((v_a->>'unit_price')::numeric, 0) <= 0 THEN
          RAISE EXCEPTION USING MESSAGE='The cart changed after the price check';
        END IF;
        v_left := v_left - (v_a->>'units')::integer;
        v_subtotal := v_subtotal + (v_a->>'unit_price')::numeric*(v_a->>'units')::integer;
        v_offer_savings := v_offer_savings + GREATEST((v_a->>'regular_price')::numeric-(v_a->>'unit_price')::numeric,0)*(v_a->>'units')::integer;
        v_order_items := v_order_items || jsonb_build_array(jsonb_build_object('product_id',v_line->'product_id','variant_id',v_line->'variant_id','variant_label',v_line->'variant_label','product_name',v_line->'product_name','product_price',(v_a->>'unit_price')::numeric,'quantity',(v_a->>'units')::integer,'total_price',(v_a->>'unit_price')::numeric*(v_a->>'units')::integer,'offer_id',v_a->'offer_id','offer_item_id',v_a->'offer_item_id','regular_price',(v_a->>'regular_price')::numeric));
      END LOOP;
      IF v_left < 0 THEN RAISE EXCEPTION USING MESSAGE='The cart changed after the price check'; END IF;
      IF v_left > 0 THEN
        v_subtotal := v_subtotal + (v_line->>'regular_price')::numeric*v_left;
        v_reg_base := v_reg_base + (v_line->>'regular_price')::numeric*v_left;
        v_order_items := v_order_items || jsonb_build_array(jsonb_build_object('product_id',v_line->'product_id','variant_id',v_line->'variant_id','variant_label',v_line->'variant_label','product_name',v_line->'product_name','product_price',(v_line->>'regular_price')::numeric,'quantity',v_left,'total_price',(v_line->>'regular_price')::numeric*v_left));
      END IF;
    END LOOP;
  END IF;
  IF p_coupon_code IS NOT NULL THEN
    SELECT * INTO v_coupon FROM coupons WHERE upper(code)=upper(p_coupon_code) AND is_active=true AND valid_from<=now() AND (valid_until IS NULL OR valid_until>=now()) FOR UPDATE;
    IF v_coupon.id IS NULL OR v_reg_base < COALESCE(v_coupon.min_order_amount,0) OR (v_coupon.usage_limit IS NOT NULL AND v_coupon.usage_count>=v_coupon.usage_limit) THEN RAISE EXCEPTION USING MESSAGE='Invalid or expired coupon code'; END IF;
    v_is_member := public.has_role(p_user_id,'member') OR public.has_role(p_user_id,'founding_member');
    IF v_coupon.audience = 'members' AND NOT v_is_member THEN RAISE EXCEPTION USING MESSAGE='This coupon is only for members'; END IF;
    IF v_coupon.audience = 'non_members' AND v_is_member THEN RAISE EXCEPTION USING MESSAGE='This coupon is only for non-member customers'; END IF;
    IF v_coupon.first_order_only THEN
      SELECT count(*) INTO v_prior_orders FROM orders WHERE user_id=p_user_id AND status <> 'cancelled';
      IF COALESCE(v_prior_orders,0) > 0 THEN RAISE EXCEPTION USING MESSAGE='This coupon is valid on your first order only'; END IF;
    END IF;
    -- Offers: the coupon works on regular-priced units only (v_reg_base = v_subtotal when no offer applies).
    v_discount := CASE WHEN v_coupon.discount_type='percentage' THEN v_reg_base*v_coupon.discount_value/100 ELSE v_coupon.discount_value END;
    v_discount := LEAST(v_reg_base,v_discount,COALESCE(v_coupon.max_discount_amount,v_discount));
  END IF;
  IF p_fulfillment_type='delivery' THEN
    SELECT value INTO v_shipping_settings FROM platform_settings WHERE key='shipping_settings';
    -- Offers: promotional units don't count toward free delivery (v_reg_base = v_subtotal when no offer applies).
    IF COALESCE((v_shipping_settings->>'enable_free_shipping')::boolean,true) AND v_reg_base>=COALESCE((v_shipping_settings->>'free_shipping_threshold')::numeric,500) THEN v_shipping:=0; ELSE v_shipping:=COALESCE((v_shipping_settings->>'flat_rate')::numeric,50); END IF;
    -- Express: its fee on top of the standard delivery charge.
    IF v_is_express THEN v_shipping := v_shipping + COALESCE((v_shipping_settings->'express'->>'fee')::numeric,49); END IF;
  END IF;
  v_total := GREATEST(v_subtotal-v_discount+v_shipping,0);
  IF p_use_wallet AND v_total>0 THEN
    PERFORM ensure_user_wallet(p_user_id);
    SELECT COALESCE(purchase_only_balance,0),COALESCE(withdrawable_balance,0) INTO v_purchase,v_withdrawable FROM wallets WHERE user_id=p_user_id FOR UPDATE;
    v_use_purchase:=LEAST(v_purchase,v_total); v_use_withdrawable:=LEAST(v_withdrawable,v_total-v_use_purchase); v_wallet_used:=v_use_purchase+v_use_withdrawable;
    UPDATE wallets SET purchase_only_balance=purchase_only_balance-v_use_purchase,withdrawable_balance=withdrawable_balance-v_use_withdrawable,balance=balance-v_wallet_used,updated_at=now() WHERE user_id=p_user_id;
  END IF;
  v_total:=v_total-v_wallet_used;
  -- Offers: a paid order must cost exactly what Razorpay was asked to charge.
  IF v_offer_mode = 'honour' AND round(v_total*100) <> round((v_quote->>'quoted_total')::numeric*100) THEN
    RAISE EXCEPTION USING MESSAGE='The order total changed while you were paying';
  END IF;
  v_order_number:=generate_order_number();
  INSERT INTO orders(user_id,order_number,status,payment_status,subtotal,discount_amount,shipping_amount,total_amount,wallet_amount_used,shipping_address,coupon_code,preferred_delivery_date,preferred_delivery_slot_id,is_cod,cod_amount,fulfillment_type,pickup_store_id,idempotency_key,delivery_type)
  VALUES(p_user_id,v_order_number,'pending',CASE WHEN v_total=0 THEN 'completed'::payment_status ELSE 'pending'::payment_status END,v_subtotal,v_discount,v_shipping,v_total,v_wallet_used,p_shipping_address-'apply_offers'-'offer_quote_id',CASE WHEN v_coupon.id IS NOT NULL THEN v_coupon.code ELSE NULL END,v_delivery_date,v_delivery_slot_id,false,0,p_fulfillment_type,p_pickup_store_id,p_idempotency_key,CASE WHEN v_is_express THEN 'express' END)
  RETURNING id INTO v_order_id;
  INSERT INTO order_items(order_id,product_id,product_name,product_price,quantity,total_price,variant_id,variant_label,offer_id,offer_item_id,regular_price)
    SELECT v_order_id,(x->>'product_id')::uuid,x->>'product_name',(x->>'product_price')::numeric,(x->>'quantity')::integer,(x->>'total_price')::numeric,NULLIF(x->>'variant_id','')::uuid,x->>'variant_label',
           (SELECT f.id FROM offers f WHERE f.id=NULLIF(x->>'offer_id','')::uuid),(SELECT i.id FROM offer_items i WHERE i.id=NULLIF(x->>'offer_item_id','')::uuid),NULLIF(x->>'regular_price','')::numeric
    FROM jsonb_array_elements(v_order_items) x;
  IF v_wallet_used>0 THEN
    INSERT INTO wallet_transactions(wallet_id,type,amount,balance_after,description,reference_id,is_withdrawable)
    SELECT id,'purchase',v_wallet_used,balance,'Wallet payment for order '||v_order_number,v_order_id,v_use_withdrawable>0 FROM wallets WHERE user_id=p_user_id;
  END IF;
  IF v_coupon.id IS NOT NULL THEN UPDATE coupons SET usage_count=usage_count+1 WHERE id=v_coupon.id; END IF;
  -- Offers: a snapshot pays for one order only.
  IF v_offer_mode = 'honour' THEN
    UPDATE offer_quote_locks SET consumed_at=now(), consumed_order_id=v_order_id WHERE id=v_quote_id;
  END IF;
  RETURN jsonb_build_object('success',true,'order_id',v_order_id,'order_number',v_order_number,'subtotal',v_subtotal,'discount_amount',v_discount,'shipping_amount',v_shipping,'total_amount',v_total,'wallet_used',v_wallet_used,'is_cod',false,'delivery_type',CASE WHEN v_is_express THEN 'express' ELSE 'standard' END)
    || CASE WHEN v_offer_mode IS NOT NULL THEN jsonb_build_object('offer_mode',v_offer_mode,'offer_lines',v_alloc,'offer_savings',v_offer_savings) ELSE '{}'::jsonb END;
EXCEPTION WHEN OTHERS THEN
  RETURN jsonb_build_object('success',false,'error',SQLERRM,'code',CASE WHEN SQLERRM ILIKE '%stock%' OR SQLERRM ILIKE '%available%' THEN 'OUT_OF_STOCK' ELSE 'ORDER_FAILED' END);
END;
$function$;

-- ---------------------------------------------------------------------------
-- quote_checkout: unchanged from drizzle/migrations/0001 except the lines
-- marked "Offers". Without apply_offers (or with the switch off) it is the
-- same dry run as before and returns the same keys.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.quote_checkout(p_user_id uuid, p_items jsonb, p_shipping_address jsonb, p_fulfillment_type text DEFAULT 'delivery', p_pickup_store_id uuid DEFAULT NULL, p_coupon_code text DEFAULT NULL, p_use_wallet boolean DEFAULT false, p_preferred_delivery_date date DEFAULT NULL, p_preferred_delivery_slot_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE v_result jsonb; v_offers boolean; v_quote_id uuid;
BEGIN
  -- Offers: one in-progress payment per customer holds offer units (an older
  -- one stays payable but stops reserving), and the offer rows stay locked
  -- until this quote's snapshot is saved, so parallel quotes can't oversell.
  v_offers := public.offers_requested(p_shipping_address) AND p_user_id IS NOT NULL
              AND jsonb_typeof(p_items) = 'array';
  IF v_offers THEN
    PERFORM public.offers_lock_for_cart(p_items);
    UPDATE offer_quote_locks SET superseded_at = now()
    WHERE user_id = p_user_id AND consumed_at IS NULL AND superseded_at IS NULL;
  END IF;
  BEGIN
    v_result := public.place_order_atomic(p_user_id, p_items, p_shipping_address, p_fulfillment_type, p_pickup_store_id, p_coupon_code, p_use_wallet, 'online', p_preferred_delivery_date, p_preferred_delivery_slot_id, NULL);
    RAISE EXCEPTION 'QUOTE_ROLLBACK';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM <> 'QUOTE_ROLLBACK' THEN
      RETURN jsonb_build_object('success', false, 'error', SQLERRM);
    END IF;
  END;
  -- Offers: save the exact decision behind the amount about to be charged.
  IF v_offers AND COALESCE((v_result->>'success')::boolean, false) AND v_result ? 'offer_lines' THEN
    INSERT INTO offer_quote_locks (user_id, lines, quoted_total, reserve_until, honour_until)
    VALUES (p_user_id, COALESCE(v_result->'offer_lines', '[]'::jsonb), (v_result->>'total_amount')::numeric,
            now() + interval '30 minutes', now() + interval '24 hours')
    RETURNING id INTO v_quote_id;
    v_result := v_result || jsonb_build_object('offer_quote_id', v_quote_id);
  END IF;
  RETURN v_result - 'order_id' - 'order_number';
END; $$;
REVOKE ALL ON FUNCTION public.quote_checkout(uuid, jsonb, jsonb, text, uuid, text, boolean, date, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.quote_checkout(uuid, jsonb, jsonb, text, uuid, text, boolean, date, uuid) TO service_role;

-- ---------------------------------------------------------------------------
-- preview_checkout: the signed-in customer's own cart priced by the server
-- (for the Stage C checkout screen). A dry run: nothing is saved, no stock,
-- wallet, coupon or offer units are held.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.preview_checkout(p_items jsonb, p_shipping_address jsonb, p_fulfillment_type text DEFAULT 'delivery', p_pickup_store_id uuid DEFAULT NULL, p_coupon_code text DEFAULT NULL, p_use_wallet boolean DEFAULT false, p_preferred_delivery_date date DEFAULT NULL, p_preferred_delivery_slot_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE v_result jsonb;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Not authorized');
  END IF;
  BEGIN
    v_result := public.place_order_atomic(auth.uid(), p_items, p_shipping_address - 'offer_quote_id', p_fulfillment_type, p_pickup_store_id, p_coupon_code, p_use_wallet, 'online', p_preferred_delivery_date, p_preferred_delivery_slot_id, NULL);
    RAISE EXCEPTION 'PREVIEW_ROLLBACK';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM <> 'PREVIEW_ROLLBACK' THEN
      RETURN jsonb_build_object('success', false, 'error', SQLERRM);
    END IF;
  END;
  RETURN v_result - 'order_id' - 'order_number';
END; $$;
REVOKE ALL ON FUNCTION public.preview_checkout(jsonb, jsonb, text, uuid, text, boolean, date, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.preview_checkout(jsonb, jsonb, text, uuid, text, boolean, date, uuid) TO authenticated;

COMMIT;
