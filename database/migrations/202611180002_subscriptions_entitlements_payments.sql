-- Metups subscriptions, quota enforcement, paid listing options and release flags.
-- Top-up expiry: Sunday 23:59:59 Harare time at the end of the calendar week
-- following purchase (the explicit assumption is documented in justifications.md).

CREATE TABLE IF NOT EXISTS public.subscription_plans (
  code text PRIMARY KEY,
  name text NOT NULL,
  price_usd numeric DEFAULT 0,
  billing_period_days integer DEFAULT 30,
  weekly_listing_allowance integer NOT NULL,
  price_cap_usd numeric,
  topup_block_size integer NOT NULL,
  topup_block_price_usd numeric NOT NULL,
  rank integer NOT NULL,
  is_active boolean DEFAULT true
);

INSERT INTO public.subscription_plans
  (code, name, price_usd, weekly_listing_allowance, price_cap_usd,
   topup_block_size, topup_block_price_usd, rank)
VALUES
  ('free', 'Free', 0, 5, 750, 10, 1.50, 0),
  ('seller', 'Seller', 2, 12, 3000, 12, 1.50, 1),
  ('pro', 'Pro', 5, 20, 6000, 20, 2.00, 2),
  ('business', 'Business', 15, 45, 15000, 35, 2.50, 3)
ON CONFLICT (code) DO UPDATE SET
  name = EXCLUDED.name, price_usd = EXCLUDED.price_usd,
  billing_period_days = EXCLUDED.billing_period_days,
  weekly_listing_allowance = EXCLUDED.weekly_listing_allowance,
  price_cap_usd = EXCLUDED.price_cap_usd,
  topup_block_size = EXCLUDED.topup_block_size,
  topup_block_price_usd = EXCLUDED.topup_block_price_usd,
  rank = EXCLUDED.rank;

CREATE TABLE IF NOT EXISTS public.user_entitlements (
  user_id uuid PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
  plan_code text NOT NULL DEFAULT 'free' REFERENCES public.subscription_plans(code),
  plan_status text NOT NULL DEFAULT 'none' CHECK (plan_status IN ('none','active','expired')),
  plan_started_at timestamptz,
  plan_period_end timestamptz,
  highest_plan_rank_reached integer NOT NULL DEFAULT 0,
  topup_credits_remaining integer NOT NULL DEFAULT 0,
  topup_expires_at timestamptz,
  is_verified_seller boolean NOT NULL DEFAULT false,
  priority_support_enabled boolean NOT NULL DEFAULT false,
  updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.user_entitlements ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS no_direct_write_entitlements ON public.user_entitlements;
CREATE POLICY no_direct_write_entitlements ON public.user_entitlements
  FOR ALL TO anon, authenticated USING (false) WITH CHECK (false);
DROP POLICY IF EXISTS entitlements_select_own ON public.user_entitlements;
CREATE POLICY entitlements_select_own ON public.user_entitlements
  FOR SELECT TO authenticated USING (auth.uid() = user_id);
REVOKE ALL ON public.user_entitlements FROM anon, authenticated;
GRANT SELECT ON public.user_entitlements TO authenticated;

CREATE TABLE IF NOT EXISTS public.feature_flags (
  key text PRIMARY KEY,
  enabled boolean DEFAULT false,
  description text,
  updated_at timestamptz DEFAULT now()
);
INSERT INTO public.feature_flags (key, description) VALUES
  ('listing_limits', 'Enforce weekly_listing_allowance'),
  ('price_cap', 'Enforce price_cap_usd'),
  ('premium_plans', 'Allow plan purchases'),
  ('commission', 'Charge commission on sold items — not in scope yet')
ON CONFLICT (key) DO NOTHING;
ALTER TABLE public.feature_flags ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.feature_flags FROM anon, authenticated;

ALTER TABLE public.products ADD COLUMN IF NOT EXISTS is_featured boolean NOT NULL DEFAULT false;
ALTER TABLE public.products ADD COLUMN IF NOT EXISTS featured_until timestamptz;
ALTER TABLE public.products ADD COLUMN IF NOT EXISTS seller_is_verified boolean NOT NULL DEFAULT false;

-- The source project does not contain the former support_payments table or
-- RPC migration. Rename it when present; otherwise bootstrap its established
-- support page contract as a payments table.
DO $$
BEGIN
  IF to_regclass('public.support_payments') IS NOT NULL
     AND to_regclass('public.payments') IS NULL THEN
    ALTER TABLE public.support_payments RENAME TO payments;
  END IF;
END;
$$;

CREATE TABLE IF NOT EXISTS public.payments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  name text NOT NULL DEFAULT '',
  email text,
  amount numeric(12,2) NOT NULL CHECK (amount > 0),
  method text NOT NULL,
  message text,
  reference text,
  purpose text NOT NULL DEFAULT 'support_tip',
  metadata jsonb NOT NULL DEFAULT '{}',
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','verified','rejected')),
  created_at timestamptz NOT NULL DEFAULT now(),
  verified_at timestamptz,
  verified_by uuid REFERENCES public.admin_users(id) ON DELETE SET NULL
);
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS purpose text NOT NULL DEFAULT 'support_tip';
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS metadata jsonb NOT NULL DEFAULT '{}';
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS user_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL;
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS name text NOT NULL DEFAULT '';
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS email text;
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS amount numeric(12,2) NOT NULL DEFAULT 0;
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS currency text NOT NULL DEFAULT 'USD';
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS payment_method text NOT NULL DEFAULT 'ecocash';
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS method text NOT NULL DEFAULT 'ecocash';
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS message text;
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS phone text;
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS provider text;
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS provider_reference text;
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS provider_poll_url text;
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS provider_status text;
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS reference text;
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS reference_number text;
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS paynow_poll_url text;
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS status text NOT NULL DEFAULT 'pending';
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS created_at timestamptz NOT NULL DEFAULT now();
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS verified_at timestamptz;
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS verified_by uuid REFERENCES public.admin_users(id) ON DELETE SET NULL;
ALTER TABLE public.payments ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.payments FROM anon, authenticated;
CREATE INDEX IF NOT EXISTS payments_purpose_status_created_idx
  ON public.payments (purpose, status, created_at DESC);

CREATE TABLE IF NOT EXISTS public.support_payment_request_limits (
  phone_hash text PRIMARY KEY,
  window_started_at timestamptz NOT NULL DEFAULT now(),
  request_count integer NOT NULL DEFAULT 0
);
ALTER TABLE public.support_payment_request_limits ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.support_payment_request_limits FROM anon, authenticated;

CREATE OR REPLACE FUNCTION public.reserve_support_payment_request(p_phone_hash text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_count integer; v_window timestamptz;
BEGIN
  INSERT INTO support_payment_request_limits (phone_hash,window_started_at,request_count)
  VALUES (p_phone_hash,now(),1)
  ON CONFLICT (phone_hash) DO UPDATE SET
    request_count=CASE WHEN support_payment_request_limits.window_started_at <= now()-interval '15 minutes'
      THEN 1 ELSE support_payment_request_limits.request_count+1 END,
    window_started_at=CASE WHEN support_payment_request_limits.window_started_at <= now()-interval '15 minutes'
      THEN now() ELSE support_payment_request_limits.window_started_at END
  RETURNING request_count,window_started_at INTO v_count,v_window;
  RETURN jsonb_build_object('allowed',v_count <= 3,'retry_at',v_window+interval '15 minutes');
END $$;
REVOKE ALL ON FUNCTION public.reserve_support_payment_request(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reserve_support_payment_request(text) TO service_role;

CREATE OR REPLACE FUNCTION public.grant_plan(p_user_id uuid, p_plan_code text, p_period_days integer DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_plan subscription_plans%ROWTYPE; v_days integer;
BEGIN
  SELECT * INTO v_plan FROM subscription_plans WHERE code = p_plan_code AND is_active;
  IF NOT FOUND THEN RAISE EXCEPTION 'PLAN_NOT_AVAILABLE' USING ERRCODE = 'P0001'; END IF;
  v_days := COALESCE(p_period_days, v_plan.billing_period_days, 30);
  IF v_days <= 0 THEN RAISE EXCEPTION 'INVALID_PERIOD'; END IF;
  INSERT INTO user_entitlements (user_id, plan_code, plan_status, plan_started_at,
    plan_period_end, highest_plan_rank_reached, updated_at)
  VALUES (p_user_id, p_plan_code, 'active', now(), now() + make_interval(days => v_days), v_plan.rank, now())
  ON CONFLICT (user_id) DO UPDATE SET
    plan_code = EXCLUDED.plan_code, plan_status = 'active',
    plan_started_at = now(), plan_period_end = EXCLUDED.plan_period_end,
    highest_plan_rank_reached = GREATEST(user_entitlements.highest_plan_rank_reached, v_plan.rank),
    updated_at = now();
  RETURN jsonb_build_object('ok', true, 'plan_code', p_plan_code, 'period_end', now() + make_interval(days => v_days));
END $$;

CREATE OR REPLACE FUNCTION public.add_listing_credits(p_user_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_plan subscription_plans%ROWTYPE; v_ent user_entitlements%ROWTYPE;
  v_expiry timestamptz;
BEGIN
  IF NOT COALESCE((SELECT enabled FROM feature_flags WHERE key='listing_limits'),false) THEN
    RAISE EXCEPTION 'LISTING_LIMITS_DISABLED' USING ERRCODE = 'P0001';
  END IF;
  INSERT INTO user_entitlements (user_id) VALUES (p_user_id) ON CONFLICT DO NOTHING;
  SELECT * INTO v_ent FROM user_entitlements WHERE user_id = p_user_id FOR UPDATE;
  IF v_ent.topup_credits_remaining > 0 AND v_ent.topup_expires_at > now() THEN
    RAISE EXCEPTION 'TOPUP_STILL_ACTIVE' USING ERRCODE = 'P0001';
  END IF;
  SELECT * INTO v_plan FROM subscription_plans WHERE code = v_ent.plan_code;
  -- Last second of the Sunday after the ISO week in which purchase occurred.
  v_expiry := (date_trunc('week', now() AT TIME ZONE 'Africa/Harare')
                 + interval '13 days 23 hours 59 minutes 59 seconds') AT TIME ZONE 'Africa/Harare';
  UPDATE user_entitlements SET topup_credits_remaining = v_plan.topup_block_size,
    topup_expires_at = v_expiry, updated_at = now() WHERE user_id = p_user_id;
  RETURN jsonb_build_object('ok', true, 'credits', v_plan.topup_block_size, 'expires_at', v_expiry);
END $$;

CREATE OR REPLACE FUNCTION public.set_verified_seller(p_user_id uuid, p_verified boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  INSERT INTO user_entitlements (user_id, is_verified_seller) VALUES (p_user_id, p_verified)
  ON CONFLICT (user_id) DO UPDATE SET is_verified_seller = EXCLUDED.is_verified_seller, updated_at = now();
  UPDATE products SET seller_is_verified = p_verified WHERE seller_id = p_user_id;
  RETURN jsonb_build_object('ok', true, 'is_verified_seller', p_verified);
END $$;

CREATE OR REPLACE FUNCTION public.is_plan_active(p_user_id uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_active boolean;
BEGIN
  IF auth.uid() IS NOT NULL AND auth.uid() <> p_user_id AND auth.role() <> 'service_role' THEN
    RAISE EXCEPTION 'NOT_AUTHORIZED' USING ERRCODE = '42501';
  END IF;
  SELECT (plan_status = 'active' AND plan_period_end > now()) INTO v_active
    FROM user_entitlements WHERE user_id = p_user_id;
  IF COALESCE(v_active,false) THEN RETURN true; END IF;
  UPDATE user_entitlements SET plan_status='expired', plan_code='free', updated_at=now()
    WHERE user_id=p_user_id AND plan_status='active' AND plan_period_end <= now();
  RETURN false;
END $$;

CREATE OR REPLACE FUNCTION public.getPerks(p_user_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_result jsonb;
BEGIN
  IF auth.uid() IS NOT NULL AND auth.uid() <> p_user_id AND auth.role() <> 'service_role' THEN
    RAISE EXCEPTION 'NOT_AUTHORIZED' USING ERRCODE = '42501';
  END IF;
  SELECT jsonb_build_object(
    'analytics_access', COALESCE((SELECT enabled FROM feature_flags WHERE key='premium_plans'),false)
      AND COALESCE(ue.highest_plan_rank_reached,0) >= 2,
    'shop_page_access', COALESCE((SELECT enabled FROM feature_flags WHERE key='premium_plans'),false)
      AND COALESCE(ue.highest_plan_rank_reached,0) >= 3,
    'csv_export_access', COALESCE((SELECT enabled FROM feature_flags WHERE key='premium_plans'),false)
      AND COALESCE(ue.highest_plan_rank_reached,0) >= 3,
    'is_verified_seller', COALESCE(ue.is_verified_seller,false)
  ) INTO v_result FROM (SELECT 1) seed LEFT JOIN user_entitlements ue ON ue.user_id=p_user_id;
  RETURN v_result;
END
$$;

CREATE OR REPLACE FUNCTION public.getQuota(p_user_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_plan_code text; v_result jsonb;
BEGIN
  IF auth.uid() IS NOT NULL AND auth.uid() <> p_user_id AND auth.role() <> 'service_role' THEN
    RAISE EXCEPTION 'NOT_AUTHORIZED' USING ERRCODE = '42501';
  END IF;
  PERFORM public.is_plan_active(p_user_id);
  SELECT plan_code INTO v_plan_code FROM user_entitlements WHERE user_id=p_user_id;
  SELECT jsonb_build_object('plan_code',p.code,
    'weekly_listing_allowance',p.weekly_listing_allowance,'price_cap_usd',p.price_cap_usd,
    'topup_block_size',p.topup_block_size,'topup_block_price_usd',p.topup_block_price_usd,
    'topup_credits_remaining',COALESCE(ue.topup_credits_remaining,0),
    'topup_expires_at',ue.topup_expires_at) INTO v_result
    FROM subscription_plans p LEFT JOIN user_entitlements ue ON ue.user_id=p_user_id AND ue.plan_code=p.code
    WHERE p.code=COALESCE(v_plan_code,'free');
  RETURN v_result;
END
$$;

CREATE OR REPLACE FUNCTION public.get_listing_controls(p_user_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF auth.uid() IS NOT NULL AND auth.uid() <> p_user_id AND auth.role() <> 'service_role' THEN
    RAISE EXCEPTION 'NOT_AUTHORIZED' USING ERRCODE = '42501';
  END IF;
  RETURN jsonb_build_object('quota', public.getQuota(p_user_id),
    'listing_limits_enabled', COALESCE((SELECT enabled FROM feature_flags WHERE key='listing_limits'),false),
    'price_cap_enabled', COALESCE((SELECT enabled FROM feature_flags WHERE key='price_cap'),false),
    'premium_plans_enabled', COALESCE((SELECT enabled FROM feature_flags WHERE key='premium_plans'),false));
END
$$;

CREATE OR REPLACE FUNCTION public.enforce_listing_entitlements()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE ent record; weekly_count integer; limits_on boolean; cap_on boolean;
BEGIN
  NEW.seller_is_verified := false;
  SELECT COALESCE(is_verified_seller,false) INTO NEW.seller_is_verified
    FROM user_entitlements WHERE user_id = NEW.seller_id;
  NEW.seller_is_verified := COALESCE(NEW.seller_is_verified,false);
  SELECT enabled INTO limits_on FROM feature_flags WHERE key = 'listing_limits';
  SELECT enabled INTO cap_on FROM feature_flags WHERE key = 'price_cap';
  IF NOT COALESCE(limits_on,false) AND NOT COALESCE(cap_on,false) THEN RETURN NEW; END IF;
  PERFORM public.is_plan_active(NEW.seller_id);
  SELECT p.weekly_listing_allowance, p.price_cap_usd,
         COALESCE(ue.topup_credits_remaining,0) AS credits, ue.topup_expires_at
    INTO ent FROM user_entitlements ue JOIN subscription_plans p ON p.code = ue.plan_code
   WHERE ue.user_id = NEW.seller_id;
  IF NOT FOUND THEN
    SELECT weekly_listing_allowance, price_cap_usd, 0 AS credits, NULL::timestamptz AS topup_expires_at
      INTO ent FROM subscription_plans WHERE code = 'free';
  END IF;
  IF COALESCE(limits_on,false) THEN
    SELECT count(*) INTO weekly_count FROM products
      WHERE seller_id = NEW.seller_id AND created_at >= now() - interval '7 days';
    IF weekly_count >= ent.weekly_listing_allowance THEN
      IF ent.credits > 0 AND ent.topup_expires_at > now() THEN
        UPDATE user_entitlements SET topup_credits_remaining = topup_credits_remaining - 1,
          updated_at = now() WHERE user_id = NEW.seller_id;
      ELSE
        RAISE EXCEPTION 'WEEKLY_LIMIT_REACHED' USING ERRCODE = 'P0001';
      END IF;
    END IF;
  END IF;
  IF COALESCE(cap_on,false) AND ent.price_cap_usd IS NOT NULL AND NEW.price > ent.price_cap_usd THEN
    RAISE EXCEPTION 'PRICE_CAP_EXCEEDED' USING ERRCODE = 'P0002';
  END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_enforce_listing_entitlements ON public.products;
CREATE TRIGGER trg_enforce_listing_entitlements BEFORE INSERT ON public.products
  FOR EACH ROW EXECUTE FUNCTION public.enforce_listing_entitlements();

CREATE OR REPLACE FUNCTION public.protect_paid_listing_fields()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    NEW.is_featured := false;
    NEW.featured_until := NULL;
    NEW.seller_is_verified := COALESCE((SELECT is_verified_seller FROM user_entitlements WHERE user_id=NEW.seller_id),false);
  ELSIF COALESCE(auth.role(),'') <> 'service_role'
        AND COALESCE(current_setting('metups.trusted_payment_settlement',true),'off') <> 'on' THEN
    NEW.is_featured := OLD.is_featured;
    NEW.featured_until := OLD.featured_until;
    NEW.seller_is_verified := COALESCE((SELECT is_verified_seller FROM user_entitlements WHERE user_id=NEW.seller_id),false);
  END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_protect_paid_listing_fields ON public.products;
CREATE TRIGGER trg_protect_paid_listing_fields BEFORE INSERT OR UPDATE ON public.products
  FOR EACH ROW EXECUTE FUNCTION public.protect_paid_listing_fields();

-- Keep feature weights independent of plans. Product queries can consume this
-- score directly; the conversational ranking service also applies these boosts.
CREATE OR REPLACE FUNCTION public.listing_visibility_boost(p_product_id uuid)
RETURNS numeric LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT CASE WHEN p.is_featured AND (p.featured_until IS NULL OR p.featured_until > now()) THEN 0.30 ELSE 0 END
    + CASE WHEN COALESCE(ue.is_verified_seller,false) THEN 0.15 ELSE 0 END
  FROM products p LEFT JOIN user_entitlements ue ON ue.user_id = p.seller_id
  WHERE p.id = p_product_id
$$;

-- Store a support request on the supplied schema, including the mobile number
-- needed when a payment provider is configured. This RPC does not claim to
-- send a mobile-money prompt; the provider integration is a separate step.
DROP FUNCTION IF EXISTS public.initiate_support_payment(text,text,numeric,text,text,uuid);
CREATE OR REPLACE FUNCTION public.initiate_support_payment(
  p_name text, p_phone text, p_amount numeric
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_id uuid; v_user uuid := auth.uid();
BEGIN
  IF NULLIF(trim(p_name),'') IS NULL OR length(trim(p_name)) > 100 THEN
    RETURN jsonb_build_object('ok',false,'error','Enter a valid name');
  END IF;
  IF NULLIF(trim(p_phone),'') IS NULL OR length(trim(p_phone)) > 24
     OR length(regexp_replace(p_phone,'[^0-9]','','g')) < 7 THEN
    RETURN jsonb_build_object('ok',false,'error','Enter a valid mobile number');
  END IF;
  IF p_amount IS NULL OR p_amount < 0.5 OR p_amount > 10000 THEN
    RETURN jsonb_build_object('ok',false,'error','Support amount must be between $0.50 and $10,000');
  END IF;
  INSERT INTO payments (name,phone,amount,method,user_id,purpose,status)
  VALUES (trim(p_name),trim(p_phone),p_amount,'ecocash',v_user,'support_tip','pending')
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('ok',true,'payment_id',v_id,'status','pending');
END $$;

CREATE OR REPLACE FUNCTION public.confirm_support_payment(p_payment_id uuid, p_reference text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  UPDATE payments SET reference = p_reference WHERE id = p_payment_id
    AND purpose = 'support_tip' AND method = 'ecocash' AND status = 'pending';
  IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'error','Payment not found or already processed'); END IF;
  RETURN jsonb_build_object('ok',true,'status','pending');
END $$;

CREATE OR REPLACE FUNCTION public.admin_get_supporters(p_token text, p_status text DEFAULT 'all', p_page integer DEFAULT 0)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_admin record; v_total integer; v_rows jsonb; v_summary jsonb;
BEGIN
  SELECT * INTO v_admin FROM _admin_check_token(p_token);
  IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'error','Invalid or expired session'); END IF;
  SELECT count(*) INTO v_total FROM payments WHERE purpose='support_tip' AND (p_status='all' OR status=p_status);
  SELECT COALESCE(jsonb_agg(to_jsonb(x)), '[]'::jsonb) INTO v_rows FROM (
    SELECT id,name,phone,email,amount,method,reference,message,status,created_at FROM payments
     WHERE purpose='support_tip' AND (p_status='all' OR status=p_status)
     ORDER BY created_at DESC OFFSET GREATEST(p_page,0)*50 LIMIT 50
  ) x;
  SELECT jsonb_build_object('total_raised',COALESCE(sum(amount) FILTER (WHERE status='verified'),0),
    'verified_count',count(*) FILTER (WHERE status='verified'),
    'pending_count',count(*) FILTER (WHERE status='pending'),
    'total_supporters',count(DISTINCT COALESCE(user_id,email))) INTO v_summary
    FROM payments WHERE purpose='support_tip';
  RETURN jsonb_build_object('ok',true,'total',v_total,'payments',v_rows,'summary',v_summary);
END $$;

CREATE OR REPLACE FUNCTION public.admin_verify_support(p_token text, p_payment_id uuid, p_action text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_admin record; v_payment payments%ROWTYPE;
BEGIN
  SELECT * INTO v_admin FROM _admin_check_token(p_token);
  IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'error','Invalid or expired session'); END IF;
  IF p_action NOT IN ('verify','reject') THEN RETURN jsonb_build_object('ok',false,'error','Invalid action'); END IF;
  SELECT * INTO v_payment FROM payments WHERE id=p_payment_id AND purpose='support_tip' FOR UPDATE;
  IF NOT FOUND OR v_payment.status <> 'pending' THEN RETURN jsonb_build_object('ok',false,'error','Payment is not pending'); END IF;
  UPDATE payments SET status=CASE WHEN p_action='verify' THEN 'verified' ELSE 'rejected' END,
    verified_at=CASE WHEN p_action='verify' THEN now() ELSE NULL END, verified_by=v_admin.admin_id
    WHERE id=p_payment_id;
  RETURN jsonb_build_object('ok',true);
END $$;

CREATE OR REPLACE FUNCTION public.admin_get_payments(p_token text, p_purpose text DEFAULT NULL, p_page integer DEFAULT 0)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_admin record; v_total integer; v_rows jsonb;
BEGIN
  SELECT * INTO v_admin FROM _admin_check_token(p_token);
  IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'error','Invalid or expired session'); END IF;
  SELECT count(*) INTO v_total FROM payments WHERE p_purpose IS NULL OR purpose=p_purpose;
  SELECT COALESCE(jsonb_agg(to_jsonb(x)),'[]'::jsonb) INTO v_rows FROM (
    SELECT * FROM payments WHERE p_purpose IS NULL OR purpose=p_purpose
    ORDER BY created_at DESC OFFSET GREATEST(p_page,0)*50 LIMIT 50
  ) x;
  RETURN jsonb_build_object('ok',true,'total',v_total,'payments',v_rows);
END $$;

CREATE OR REPLACE FUNCTION public.admin_get_feature_flags(p_token text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_admin record; v_flags jsonb;
BEGIN
  SELECT * INTO v_admin FROM _admin_check_token(p_token);
  IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'error','Invalid or expired session'); END IF;
  SELECT COALESCE(jsonb_agg(to_jsonb(f) ORDER BY key),'[]'::jsonb) INTO v_flags FROM feature_flags f;
  RETURN jsonb_build_object('ok',true,'flags',v_flags);
END $$;

CREATE OR REPLACE FUNCTION public.admin_set_feature_flag(p_token text, p_key text, p_enabled boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_admin record;
BEGIN
  SELECT * INTO v_admin FROM _admin_check_token(p_token);
  IF NOT FOUND OR v_admin.admin_role > 1 THEN RETURN jsonb_build_object('ok',false,'error','Admin permission required'); END IF;
  UPDATE feature_flags SET enabled=p_enabled, updated_at=now() WHERE key=p_key;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'error','Unknown feature flag'); END IF;
  RETURN jsonb_build_object('ok',true);
END $$;

CREATE OR REPLACE FUNCTION public.initiate_paid_payment(
  p_purpose text, p_method text, p_amount numeric, p_metadata jsonb DEFAULT '{}'
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_user uuid := auth.uid(); v_expected numeric; v_plan subscription_plans%ROWTYPE;
  v_duration integer; v_id uuid;
BEGIN
  IF v_user IS NULL OR p_method NOT IN ('ecocash','card') THEN
    RETURN jsonb_build_object('ok',false,'error','Sign in and select a supported payment method');
  END IF;
  IF p_purpose='extra_listings' AND EXISTS (
    SELECT 1 FROM user_entitlements WHERE user_id=v_user
      AND topup_credits_remaining > 0 AND topup_expires_at > now()
  ) THEN RETURN jsonb_build_object('ok',false,'error','Your current listing top-up still has credits'); END IF;
  IF p_purpose='extra_listings' AND NOT COALESCE((SELECT enabled FROM feature_flags WHERE key='listing_limits'),false) THEN
    RETURN jsonb_build_object('ok',false,'error','Listing top-ups are unavailable while listing limits are off');
  END IF;
  CASE p_purpose
    WHEN 'plan_purchase' THEN
      IF NOT COALESCE((SELECT enabled FROM feature_flags WHERE key='premium_plans'),false) THEN
        RETURN jsonb_build_object('ok',false,'error','Plan purchases are not available yet');
      END IF;
      SELECT * INTO v_plan FROM subscription_plans WHERE code=p_metadata->>'plan_code' AND code <> 'free' AND is_active;
      IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'error','Plan is unavailable'); END IF;
      v_expected := v_plan.price_usd;
    WHEN 'extra_listings' THEN
      SELECT p.* INTO v_plan FROM subscription_plans p JOIN user_entitlements ue ON ue.plan_code=p.code
        WHERE ue.user_id=v_user;
      IF NOT FOUND THEN SELECT * INTO v_plan FROM subscription_plans WHERE code='free'; END IF;
      v_expected := v_plan.topup_block_price_usd;
    WHEN 'verified_badge' THEN v_expected := 2.00;
    WHEN 'featured_listing' THEN
      v_duration := (p_metadata->>'duration_days')::integer;
      IF v_duration=7 THEN v_expected:=0.50; ELSIF v_duration=30 THEN v_expected:=1.50;
      ELSE RETURN jsonb_build_object('ok',false,'error','Choose a 7 or 30 day promotion'); END IF;
      IF NOT EXISTS (SELECT 1 FROM products WHERE id=(p_metadata->>'listing_id')::uuid AND seller_id=v_user) THEN
        RETURN jsonb_build_object('ok',false,'error','Listing not found or not owned by you');
      END IF;
    ELSE RETURN jsonb_build_object('ok',false,'error','Unsupported payment purpose');
  END CASE;
  IF p_amount <> v_expected THEN RETURN jsonb_build_object('ok',false,'error','Payment amount does not match the selected option'); END IF;
  -- Card checkout must use the configured embedded provider adapter. Until
  -- that server endpoint is installed, do not create a payment that implies a
  -- hosted redirect or could be mistaken for an initiated card transaction.
  IF p_method='card' THEN
    RETURN jsonb_build_object('ok',false,'error','Embedded card checkout is not configured yet; choose EcoCash for now');
  END IF;
  INSERT INTO payments (user_id,name,email,amount,method,purpose,metadata,status)
  SELECT v_user, COALESCE(full_name,email,''), email, p_amount, p_method, p_purpose, COALESCE(p_metadata,'{}'), 'pending'
    FROM profiles WHERE id=v_user RETURNING id INTO v_id;
  RETURN jsonb_build_object('ok',true,'payment_id',v_id,'mode','in_page');
END $$;

CREATE OR REPLACE FUNCTION public.settle_paid_payment(p_payment_id uuid, p_reference text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_payment payments%ROWTYPE; v_result jsonb;
BEGIN
  SELECT * INTO v_payment FROM payments WHERE id=p_payment_id AND purpose <> 'support_tip' FOR UPDATE;
  IF NOT FOUND OR v_payment.status <> 'pending' THEN RETURN jsonb_build_object('ok',false,'error','Payment not found or already settled'); END IF;
  PERFORM set_config('metups.trusted_payment_settlement','on',true);
  CASE v_payment.purpose
    WHEN 'plan_purchase' THEN v_result := grant_plan(v_payment.user_id,v_payment.metadata->>'plan_code',NULL);
    WHEN 'extra_listings' THEN v_result := add_listing_credits(v_payment.user_id);
    WHEN 'verified_badge' THEN v_result := set_verified_seller(v_payment.user_id,true);
    WHEN 'featured_listing' THEN
      UPDATE products SET is_featured=true,featured_until=now() + make_interval(days => (v_payment.metadata->>'duration_days')::integer)
       WHERE id=(v_payment.metadata->>'listing_id')::uuid AND seller_id=v_payment.user_id;
      IF NOT FOUND THEN RAISE EXCEPTION 'LISTING_NOT_FOUND'; END IF;
      v_result := jsonb_build_object('ok',true);
    ELSE RETURN jsonb_build_object('ok',false,'error','Unsupported payment purpose');
  END CASE;
  UPDATE payments SET status='verified',reference=COALESCE(p_reference,reference),verified_at=now() WHERE id=p_payment_id;
  RETURN COALESCE(v_result,jsonb_build_object('ok',true));
END $$;

CREATE OR REPLACE FUNCTION public.confirm_paid_payment_reference(p_payment_id uuid, p_reference text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  UPDATE payments SET reference=p_reference WHERE id=p_payment_id AND user_id=auth.uid()
    AND purpose <> 'support_tip' AND method='ecocash' AND status='pending';
  IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'error','Payment was not found or is no longer pending'); END IF;
  RETURN jsonb_build_object('ok',true,'status','pending');
END $$;

CREATE OR REPLACE FUNCTION public.admin_verify_paid_payment(p_token text, p_payment_id uuid, p_action text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_admin record; v_payment payments%ROWTYPE; v_result jsonb;
BEGIN
  SELECT * INTO v_admin FROM _admin_check_token(p_token);
  IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'error','Invalid or expired session'); END IF;
  SELECT * INTO v_payment FROM payments WHERE id=p_payment_id AND purpose <> 'support_tip' FOR UPDATE;
  IF NOT FOUND OR v_payment.status <> 'pending' THEN RETURN jsonb_build_object('ok',false,'error','Payment is not pending'); END IF;
  IF p_action='reject' THEN
    UPDATE payments SET status='rejected',verified_by=v_admin.admin_id WHERE id=p_payment_id;
    RETURN jsonb_build_object('ok',true);
  ELSIF p_action='verify' THEN
    v_result := settle_paid_payment(p_payment_id,v_payment.reference);
    IF COALESCE((v_result->>'ok')::boolean,false) THEN
      UPDATE payments SET verified_by=v_admin.admin_id WHERE id=p_payment_id;
    END IF;
    RETURN v_result;
  END IF;
  RETURN jsonb_build_object('ok',false,'error','Invalid action');
END $$;

-- User reads are scoped to the active session; privileged mutations are reserved
-- to trusted service-role callers (payment settlement/admin backend).
REVOKE ALL ON FUNCTION public.grant_plan(uuid,text,integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.add_listing_credits(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.set_verified_seller(uuid,boolean) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.settle_paid_payment(uuid,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.grant_plan(uuid,text,integer), public.add_listing_credits(uuid),
  public.set_verified_seller(uuid,boolean), public.settle_paid_payment(uuid,text) TO service_role;
REVOKE ALL ON FUNCTION public.is_plan_active(uuid), public.getPerks(uuid), public.getQuota(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_plan_active(uuid), public.getPerks(uuid), public.getQuota(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_listing_controls(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.initiate_support_payment(text,text,numeric),
  public.initiate_paid_payment(text,text,numeric,jsonb),
  public.confirm_support_payment(uuid,text), public.confirm_paid_payment_reference(uuid,text),
  public.admin_verify_paid_payment(text,uuid,text), public.admin_get_supporters(text,text,integer),
  public.admin_verify_support(text,uuid,text), public.admin_get_payments(text,text,integer),
  public.admin_get_feature_flags(text), public.admin_set_feature_flag(text,text,boolean) TO anon, authenticated;
REVOKE ALL ON FUNCTION public.initiate_support_payment(text,text,numeric) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.initiate_paid_payment(text,text,numeric,jsonb),
  public.confirm_paid_payment_reference(uuid,text), public.admin_verify_paid_payment(text,uuid,text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.initiate_paid_payment(text,text,numeric,jsonb),
  public.confirm_paid_payment_reference(uuid,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_verify_paid_payment(text,uuid,text) TO authenticated;
REVOKE ALL ON FUNCTION public.enforce_listing_entitlements(), public.listing_visibility_boost(uuid) FROM PUBLIC, anon, authenticated;
