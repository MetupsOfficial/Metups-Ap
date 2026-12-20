-- Per-account feature access for controlled previews and testing.
CREATE TABLE IF NOT EXISTS public.profile_feature_overrides (
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  feature_key text NOT NULL REFERENCES public.feature_flags(key) ON DELETE CASCADE,
  enabled boolean NOT NULL DEFAULT true,
  granted_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (user_id, feature_key)
);
ALTER TABLE public.profile_feature_overrides ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.profile_feature_overrides FROM anon, authenticated;

CREATE OR REPLACE FUNCTION public.metups_feature_enabled_for_user(p_user_id uuid, p_key text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT COALESCE(
    (SELECT o.enabled FROM public.profile_feature_overrides o
      WHERE o.user_id = p_user_id AND o.feature_key = p_key),
    (SELECT f.enabled FROM public.feature_flags f WHERE f.key = p_key), false)
$$;
REVOKE ALL ON FUNCTION public.metups_feature_enabled_for_user(uuid,text) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.admin_get_test_accounts(p_token text, p_query text DEFAULT '')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_admin record; v_accounts jsonb;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND OR v_admin.admin_role > 1 THEN RETURN jsonb_build_object('ok',false,'error','Administrator access required'); END IF;
  SELECT COALESCE(jsonb_agg(jsonb_build_object('id', x.id, 'name', x.name, 'email', x.email, 'overrides', x.overrides)
    ORDER BY x.name), '[]'::jsonb) INTO v_accounts
  FROM (
    SELECT p.id, COALESCE(p.full_name, p.email, 'Account') AS name, p.email,
      COALESCE((SELECT jsonb_object_agg(o.feature_key, o.enabled) FROM public.profile_feature_overrides o WHERE o.user_id=p.id), '{}'::jsonb) AS overrides
    FROM public.profiles p
    WHERE COALESCE(p.full_name,'') ILIKE '%' || COALESCE(p_query,'') || '%'
       OR COALESCE(p.email,'') ILIKE '%' || COALESCE(p_query,'') || '%'
    ORDER BY p.created_at DESC LIMIT 50
  ) x;
  RETURN jsonb_build_object('ok',true,'accounts',v_accounts,
    'features',(SELECT COALESCE(jsonb_agg(to_jsonb(f) ORDER BY f.key),'[]'::jsonb) FROM public.feature_flags f));
END $$;

CREATE OR REPLACE FUNCTION public.admin_set_account_feature(
  p_token text, p_user_id uuid, p_key text, p_enabled boolean
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_admin record;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND OR v_admin.admin_role > 1 THEN RETURN jsonb_build_object('ok',false,'error','Administrator access required'); END IF;
  IF NOT EXISTS (SELECT 1 FROM public.profiles WHERE id=p_user_id) OR NOT EXISTS (SELECT 1 FROM public.feature_flags WHERE key=p_key) THEN
    RETURN jsonb_build_object('ok',false,'error','Account or feature was not found');
  END IF;
  IF p_enabled THEN
    INSERT INTO public.profile_feature_overrides(user_id,feature_key,enabled,granted_by)
    VALUES (p_user_id,p_key,true,(SELECT au.profile_id FROM public.admin_users au WHERE au.id=v_admin.admin_id))
    ON CONFLICT (user_id,feature_key) DO UPDATE SET enabled=true,granted_by=EXCLUDED.granted_by,updated_at=now();
  ELSE
    DELETE FROM public.profile_feature_overrides WHERE user_id=p_user_id AND feature_key=p_key;
  END IF;
  RETURN jsonb_build_object('ok',true);
END $$;

CREATE OR REPLACE FUNCTION public.add_listing_credits(p_user_id uuid, p_timezone text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_plan public.subscription_plans%ROWTYPE; v_ent public.user_entitlements%ROWTYPE; v_tz text; v_expiry timestamptz;
BEGIN
  IF NOT public.metups_feature_enabled_for_user(p_user_id,'listing_limits') THEN RAISE EXCEPTION 'LISTING_LIMITS_DISABLED' USING ERRCODE='P0001'; END IF;
  INSERT INTO public.user_entitlements(user_id) VALUES(p_user_id) ON CONFLICT DO NOTHING;
  SELECT * INTO v_ent FROM public.user_entitlements WHERE user_id=p_user_id FOR UPDATE;
  IF v_ent.topup_credits_remaining > 0 AND v_ent.topup_expires_at > now() THEN RAISE EXCEPTION 'TOPUP_STILL_ACTIVE' USING ERRCODE='P0001'; END IF;
  SELECT * INTO v_plan FROM public.subscription_plans WHERE code=v_ent.plan_code;
  SELECT name INTO v_tz FROM pg_timezone_names WHERE name=p_timezone;
  v_tz := COALESCE(v_tz,'UTC');
  v_expiry := ((now() AT TIME ZONE v_tz) + interval '7 days') AT TIME ZONE v_tz;
  UPDATE public.user_entitlements SET topup_credits_remaining=v_plan.topup_block_size,topup_expires_at=v_expiry,topup_timezone=v_tz,updated_at=now() WHERE user_id=p_user_id;
  RETURN jsonb_build_object('ok',true,'credits',v_plan.topup_block_size,'expires_at',v_expiry,'timezone',v_tz);
END $$;

CREATE OR REPLACE FUNCTION public.get_listing_controls(p_user_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF auth.uid() IS NOT NULL AND auth.uid() <> p_user_id AND auth.role() <> 'service_role' THEN
    RAISE EXCEPTION 'NOT_AUTHORIZED' USING ERRCODE = '42501';
  END IF;
  RETURN jsonb_build_object('quota', public.getQuota(p_user_id),
    'listing_limits_enabled', public.metups_feature_enabled_for_user(p_user_id,'listing_limits'),
    'price_cap_enabled', public.metups_feature_enabled_for_user(p_user_id,'price_cap'),
    'premium_plans_enabled', public.metups_feature_enabled_for_user(p_user_id,'premium_plans'),
    'plans', (SELECT COALESCE(jsonb_agg(jsonb_build_object('code',code,'name',name,'price_usd',price_usd,'billing_period_days',billing_period_days,
      'weekly_listing_allowance',weekly_listing_allowance,'price_cap_usd',price_cap_usd) ORDER BY rank),'[]'::jsonb)
      FROM public.subscription_plans WHERE is_active AND code <> 'free'));
END $$;

CREATE OR REPLACE FUNCTION public.enforce_listing_entitlements()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE ent record; weekly_count integer; limits_on boolean; cap_on boolean;
BEGIN
  NEW.seller_is_verified := COALESCE((SELECT is_verified_seller FROM public.user_entitlements WHERE user_id=NEW.seller_id),false);
  limits_on := public.metups_feature_enabled_for_user(NEW.seller_id,'listing_limits');
  cap_on := public.metups_feature_enabled_for_user(NEW.seller_id,'price_cap');
  IF NOT COALESCE(limits_on,false) AND NOT COALESCE(cap_on,false) THEN RETURN NEW; END IF;
  PERFORM public.is_plan_active(NEW.seller_id);
  SELECT p.weekly_listing_allowance, p.price_cap_usd, COALESCE(ue.topup_credits_remaining,0) AS credits, ue.topup_expires_at
    INTO ent FROM public.user_entitlements ue JOIN public.subscription_plans p ON p.code=ue.plan_code WHERE ue.user_id=NEW.seller_id;
  IF NOT FOUND THEN
    SELECT weekly_listing_allowance, price_cap_usd, 0 AS credits, NULL::timestamptz AS topup_expires_at
      INTO ent FROM public.subscription_plans WHERE code='free';
  END IF;
  IF COALESCE(limits_on,false) THEN
    SELECT count(*) INTO weekly_count FROM public.products WHERE seller_id=NEW.seller_id AND created_at >= now()-interval '7 days';
    IF weekly_count >= ent.weekly_listing_allowance THEN
      IF ent.credits > 0 AND ent.topup_expires_at > now() THEN
        UPDATE public.user_entitlements SET topup_credits_remaining=topup_credits_remaining-1,updated_at=now() WHERE user_id=NEW.seller_id;
      ELSE RAISE EXCEPTION 'WEEKLY_LIMIT_REACHED' USING ERRCODE='P0001'; END IF;
    END IF;
  END IF;
  IF COALESCE(cap_on,false) AND ent.price_cap_usd IS NOT NULL AND NEW.price > ent.price_cap_usd THEN
    RAISE EXCEPTION 'Price cap of $% exceeded. Your % plan allows listings up to $%.',
      ent.price_cap_usd, COALESCE((SELECT name FROM public.subscription_plans p JOIN public.user_entitlements ue ON ue.plan_code=p.code WHERE ue.user_id=NEW.seller_id),'Free'), ent.price_cap_usd
      USING ERRCODE='P0002';
  END IF;
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION public.initiate_paid_payment(
  p_purpose text, p_method text, p_amount numeric, p_metadata jsonb DEFAULT '{}'
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_user uuid := auth.uid(); v_expected numeric; v_plan public.subscription_plans%ROWTYPE;
  v_duration integer; v_id uuid; v_meta jsonb := COALESCE(p_metadata,'{}'::jsonb); v_timezone text;
BEGIN
  IF v_user IS NULL OR p_method <> 'ecocash' THEN RETURN jsonb_build_object('ok',false,'error','Sign in and choose EcoCash to continue'); END IF;
  IF NOT public.metups_feature_enabled_for_user(v_user,'premium_plans') THEN RETURN jsonb_build_object('ok',false,'error','Metups payments are not available yet'); END IF;
  PERFORM public.is_plan_active(v_user);
  v_timezone := COALESCE(NULLIF(v_meta->>'timezone',''), 'UTC');
  IF NOT EXISTS (SELECT 1 FROM pg_timezone_names WHERE name=v_timezone) THEN v_timezone := 'UTC'; END IF;
  v_meta := v_meta || jsonb_build_object('timezone',v_timezone);
  CASE p_purpose
    WHEN 'plan_purchase' THEN
      SELECT * INTO v_plan FROM public.subscription_plans WHERE code=v_meta->>'plan_code' AND code <> 'free' AND is_active;
      IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'error','Plan is unavailable'); END IF;
      v_expected := v_plan.price_usd;
    WHEN 'extra_listings' THEN
      IF NOT public.metups_feature_enabled_for_user(v_user,'listing_limits') THEN RETURN jsonb_build_object('ok',false,'error','Listing top-ups are not available yet'); END IF;
      IF EXISTS (SELECT 1 FROM public.user_entitlements WHERE user_id=v_user AND topup_credits_remaining>0 AND topup_expires_at>now()) THEN
        RETURN jsonb_build_object('ok',false,'error','Your current listing top-up still has credits');
      END IF;
      SELECT p.* INTO v_plan FROM public.subscription_plans p JOIN public.user_entitlements ue ON ue.plan_code=p.code WHERE ue.user_id=v_user;
      IF NOT FOUND THEN SELECT * INTO v_plan FROM public.subscription_plans WHERE code='free'; END IF;
      v_expected := v_plan.topup_block_price_usd;
    WHEN 'verified_badge' THEN v_expected := 2.00;
    WHEN 'featured_listing' THEN
      v_duration := (v_meta->>'duration_days')::integer;
      IF v_duration=7 THEN v_expected:=0.50; ELSIF v_duration=30 THEN v_expected:=1.50;
      ELSE RETURN jsonb_build_object('ok',false,'error','Choose a 7 or 30 day promotion'); END IF;
      IF v_meta ? 'listing_draft' THEN
        IF jsonb_typeof(v_meta->'listing_draft') <> 'object' OR NULLIF(v_meta->'listing_draft'->>'title','') IS NULL
          OR NULLIF(v_meta->'listing_draft'->>'description','') IS NULL OR NULLIF(v_meta->'listing_draft'->>'category','') IS NULL
          OR NULLIF(v_meta->'listing_draft'->>'location','') IS NULL OR (v_meta->'listing_draft'->>'price')::numeric <= 0 THEN
          RETURN jsonb_build_object('ok',false,'error','Listing details are incomplete');
        END IF;
      ELSIF NOT EXISTS (SELECT 1 FROM public.products WHERE id=(v_meta->>'listing_id')::uuid AND seller_id=v_user) THEN
        RETURN jsonb_build_object('ok',false,'error','Listing not found or not owned by you');
      END IF;
    ELSE RETURN jsonb_build_object('ok',false,'error','Unsupported payment purpose');
  END CASE;
  IF p_amount IS NULL OR p_amount <> v_expected THEN RETURN jsonb_build_object('ok',false,'error','Payment amount does not match the selected option'); END IF;
  INSERT INTO public.payments (user_id,name,email,amount,currency,method,payment_method,purpose,metadata,status)
  SELECT v_user,COALESCE(full_name,email,''),email,p_amount,'USD','ecocash','ecocash',p_purpose,v_meta,'pending' FROM public.profiles WHERE id=v_user RETURNING id INTO v_id;
  RETURN jsonb_build_object('ok',true,'payment_id',v_id,'mode','paynow_mobile');
END $$;

GRANT EXECUTE ON FUNCTION public.admin_get_test_accounts(text,text), public.admin_set_account_feature(text,uuid,text,boolean) TO anon, authenticated;
