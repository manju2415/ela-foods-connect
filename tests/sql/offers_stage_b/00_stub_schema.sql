-- Minimal stand-in for the production objects that place_order_atomic,
-- quote_checkout, place_paid_order and the offers migrations depend on.
-- Load order (see README.md): this file, then the real migrations
-- drizzle 0001 -> 20261006 -> 20261101 express -> 20261103200000 offers A,
-- then 05_baseline.sql, then 20261104100000 offers B, then the tests.
DO $$ BEGIN
  CREATE ROLE anon NOLOGIN; CREATE ROLE authenticated NOLOGIN; CREATE ROLE service_role NOLOGIN;
EXCEPTION WHEN duplicate_object THEN NULL; END $$;
CREATE SCHEMA IF NOT EXISTS auth;
CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS
$$ SELECT nullif(current_setting('test.uid', true), '')::uuid $$;
GRANT USAGE ON SCHEMA auth TO anon, authenticated, service_role;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;

CREATE TYPE public.app_role AS ENUM ('super_admin', 'admin', 'founding_member', 'member', 'delivery_partner', 'mlm_admin');
CREATE TYPE public.order_status AS ENUM ('pending','confirmed','processing','shipped','out_for_delivery','delivered','cancelled','undelivered','return_initiated','return_in_transit','returned');
CREATE TYPE public.payment_status AS ENUM ('pending','completed','failed','refunded');

CREATE TABLE public.user_roles (user_id uuid, role app_role);
CREATE FUNCTION public.has_role(_user_id uuid, _role app_role) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS
$$ SELECT EXISTS (SELECT 1 FROM user_roles WHERE user_id = _user_id AND role = _role) $$;

CREATE TABLE public.platform_settings (id uuid DEFAULT gen_random_uuid(), key text UNIQUE NOT NULL, value jsonb NOT NULL,
  description text, updated_by uuid, updated_at timestamptz DEFAULT now(), created_at timestamptz DEFAULT now());
ALTER TABLE public.platform_settings ENABLE ROW LEVEL SECURITY;
CREATE POLICY "Anyone can view settings" ON public.platform_settings FOR SELECT USING (true);

CREATE TABLE public.categories (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), name text, parent_id uuid, delivery_weekdays smallint[]);
CREATE TABLE public.delivery_date_overrides (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), override_date date, category_id uuid, is_available boolean);
CREATE TABLE public.stores (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), name text, is_active boolean DEFAULT true,
  latitude double precision, longitude double precision, opening_time time, closing_time time);

CREATE TABLE public.products (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), name text NOT NULL, slug text NOT NULL, category_id uuid,
  price numeric NOT NULL, member_price numeric, images text[], is_active boolean DEFAULT true, stock_quantity integer DEFAULT 50);
CREATE TABLE public.product_variants (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  label text NOT NULL, price numeric NOT NULL, member_price numeric, is_active boolean NOT NULL DEFAULT true, stock_quantity integer DEFAULT 50);
CREATE TABLE public.store_inventory (store_id uuid, product_id uuid, stock_quantity integer, PRIMARY KEY (store_id, product_id));
ALTER TABLE public.products ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.product_variants ENABLE ROW LEVEL SECURITY;
CREATE POLICY "read products" ON public.products FOR SELECT USING (true);
CREATE POLICY "read variants" ON public.product_variants FOR SELECT USING (true);

CREATE TABLE public.coupons (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), code text NOT NULL, discount_type text NOT NULL, discount_value numeric NOT NULL,
  min_order_amount numeric, max_discount_amount numeric, usage_limit integer, usage_count integer NOT NULL DEFAULT 0,
  is_active boolean NOT NULL DEFAULT true, valid_from timestamptz NOT NULL DEFAULT now() - interval '1 day', valid_until timestamptz,
  audience text NOT NULL DEFAULT 'all', first_order_only boolean NOT NULL DEFAULT false);

CREATE TABLE public.orders (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), user_id uuid NOT NULL, order_number text NOT NULL,
  status order_status NOT NULL DEFAULT 'pending', payment_status payment_status NOT NULL DEFAULT 'pending',
  subtotal numeric NOT NULL DEFAULT 0, discount_amount numeric DEFAULT 0, shipping_amount numeric DEFAULT 0,
  total_amount numeric NOT NULL DEFAULT 0, wallet_amount_used numeric DEFAULT 0, shipping_address jsonb,
  coupon_code text, preferred_delivery_date date, preferred_delivery_slot_id uuid, is_cod boolean DEFAULT false,
  cod_amount numeric DEFAULT 0, fulfillment_type text NOT NULL DEFAULT 'delivery', pickup_store_id uuid,
  idempotency_key text, created_at timestamptz NOT NULL DEFAULT now());
CREATE UNIQUE INDEX orders_user_idem ON public.orders (user_id, idempotency_key);
CREATE TABLE public.order_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  product_id uuid, product_name text NOT NULL, product_price numeric NOT NULL, quantity integer NOT NULL,
  total_price numeric NOT NULL, variant_id uuid, variant_label text, created_at timestamptz DEFAULT now());
ALTER TABLE public.orders ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.order_items ENABLE ROW LEVEL SECURITY;
CREATE POLICY "Users can create their own orders" ON public.orders FOR INSERT
  WITH CHECK (auth.uid() = user_id AND COALESCE(wallet_amount_used, 0) = 0 AND payment_status = 'pending' AND status = 'pending');
CREATE POLICY "Users read own orders" ON public.orders FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY "Users can create their own order items" ON public.order_items FOR INSERT TO authenticated
  WITH CHECK (EXISTS (SELECT 1 FROM orders o WHERE o.id = order_id AND o.user_id = auth.uid() AND o.status = 'pending' AND o.payment_status = 'pending'));
CREATE POLICY "Users read own order items" ON public.order_items FOR SELECT
  USING (EXISTS (SELECT 1 FROM orders o WHERE o.id = order_id AND o.user_id = auth.uid()));

CREATE TABLE public.wallets (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), user_id uuid UNIQUE NOT NULL,
  balance numeric NOT NULL DEFAULT 0, purchase_only_balance numeric NOT NULL DEFAULT 0, withdrawable_balance numeric NOT NULL DEFAULT 0,
  updated_at timestamptz DEFAULT now());
CREATE TABLE public.wallet_transactions (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), wallet_id uuid, type text, amount numeric,
  balance_after numeric, description text, reference_id uuid, is_withdrawable boolean, created_at timestamptz DEFAULT now());
CREATE FUNCTION public.ensure_user_wallet(p_user_id uuid) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v uuid;
BEGIN
  SELECT id INTO v FROM wallets WHERE user_id = p_user_id;
  IF v IS NULL THEN INSERT INTO wallets(user_id) VALUES (p_user_id) RETURNING id INTO v; END IF;
  RETURN v;
END $$;
CREATE SEQUENCE public.order_number_seq;
CREATE FUNCTION public.generate_order_number() RETURNS text LANGUAGE sql AS
$$ SELECT 'ELA' || lpad(nextval('public.order_number_seq')::text, 6, '0') $$;

CREATE TABLE public.payment_attempts (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), payment_id text, razorpay_order_id text, status text);

-- Supabase defaults: new tables/functions are granted to the API roles.
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon, authenticated, service_role;
ALTER ROLE service_role BYPASSRLS;

-- ---------------------------------------------------------------------------
-- Fixtures
--   ...0a super admin · ...c1 non-member · ...c2 member · ...c3 non-member
--   ...c4 non-member with wallet 1000 · ...c5 founding member
-- ---------------------------------------------------------------------------
INSERT INTO user_roles VALUES ('00000000-0000-0000-0000-00000000000a', 'super_admin'),
                              ('00000000-0000-0000-0000-0000000000c2', 'member'),
                              ('00000000-0000-0000-0000-0000000000c5', 'founding_member');
INSERT INTO platform_settings (key, value) VALUES
  ('shipping_settings', '{"enable_free_shipping": true, "free_shipping_threshold": 500, "flat_rate": 50,
                          "express": {"enabled": true, "radius_km": 10, "fee": 49, "eta_minutes": 120}}');
INSERT INTO stores (id, name, latitude, longitude) VALUES
  ('50000000-0000-0000-0000-000000000001', 'Main store', 12.9716, 77.5946);
INSERT INTO products (id, name, slug, price, member_price, stock_quantity) VALUES
  ('10000000-0000-0000-0000-000000000001', 'Rice 5kg', 'rice', 300, 280, 50),
  ('10000000-0000-0000-0000-000000000002', 'Salt 1kg', 'salt', 30, 28, 50),
  ('10000000-0000-0000-0000-000000000003', 'Oil 1L', 'oil', 200, 190, 50),
  ('10000000-0000-0000-0000-000000000004', 'Atta', 'atta', 0, NULL, 0),
  ('10000000-0000-0000-0000-000000000005', 'Saffron', 'saffron', 100, NULL, 1),
  ('10000000-0000-0000-0000-000000000006', 'Ghee', 'ghee', 250, 240, 50),
  ('10000000-0000-0000-0000-000000000007', 'Tea', 'tea', 120, 110, 50);
INSERT INTO product_variants (id, product_id, label, price, member_price, stock_quantity) VALUES
  ('20000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-000000000004', '1 kg', 60, 55, 50),
  ('20000000-0000-0000-0000-000000000002', '10000000-0000-0000-0000-000000000004', '5 kg', 270, 250, 50);
INSERT INTO store_inventory VALUES ('50000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-000000000001', 5);
INSERT INTO coupons (code, discount_type, discount_value, min_order_amount, max_discount_amount, audience, first_order_only) VALUES
  ('PCT10', 'percentage', 10, 200, 100, 'all', false),
  ('FLAT50', 'flat', 50, 300, NULL, 'all', false),
  ('FLAT999', 'flat', 999, 0, NULL, 'all', false),
  ('MEMB', 'flat', 20, 0, NULL, 'members', false),
  ('FIRST', 'flat', 25, 0, NULL, 'all', true);
INSERT INTO wallets (user_id, balance, purchase_only_balance, withdrawable_balance) VALUES
  ('00000000-0000-0000-0000-0000000000c3', 100, 60, 40),
  ('00000000-0000-0000-0000-0000000000c4', 1000, 1000, 0);
