-- Connect paid plans, top-ups, verification and promotions to the existing
-- Paynow Worker flow. Prices remain aligned with the current application.

DROP FUNCTION IF EXISTS public.add_listing_credits(uuid);

CREATE OR REPLACE FUNCTION public.initiate_paid_payment(
  p_purpose text, p_method text, p_amount numeric, p_metadata jsonb DEFAULT '{}'
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_user uuid := auth.uid(); v_expected numeric; v_plan public.subscription_plans%ROWTYPE;
  v_duration integer; v_id uuid; v_meta jsonb := COALESCE(p_metadata,'{}'::jsonb);
  v_timezone text;
BEGIN
  IF v_user IS NULL OR p_method <> 'ecocash' THEN
    RETURN jsonb_build_object('ok',false,'error','Sign in and choose EcoCash to continue');
  END IF;
  IF NOT COALESCE((SELECT enabled FROM public.feature_flags WHERE key='premium_plans'),false) THEN
    RETURN jsonb_build_object('ok',false,'error','Metups payments are not available yet');
  END IF;
  PERFORM public.is_plan_active(v_user);
  v_timezone := COALESCE(NULLIF(v_meta->>'timezone',''), 'UTC');
  IF NOT EXISTS (SELECT 1 FROM pg_timezone_names WHERE name=v_timezone) THEN v_timezone := 'UTC'; END IF;
  v_meta := v_meta || jsonb_build_object('timezone',v_timezone);

  CASE p_purpose
    WHEN 'plan_purchase' THEN
      SELECT * INTO v_plan FROM public.subscription_plans
      WHERE code=v_meta->>'plan_code' AND code <> 'free' AND is_active;
      IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'error','Plan is unavailable'); END IF;
      v_expected := v_plan.price_usd;
    WHEN 'extra_listings' THEN
      IF NOT COALESCE((SELECT enabled FROM public.feature_flags WHERE key='listing_limits'),false) THEN
        RETURN jsonb_build_object('ok',false,'error','Listing top-ups are not available yet');
      END IF;
      IF EXISTS (SELECT 1 FROM public.user_entitlements WHERE user_id=v_user
        AND topup_credits_remaining>0 AND topup_expires_at>now()) THEN
        RETURN jsonb_build_object('ok',false,'error','Your current listing top-up still has credits');
      END IF;
      SELECT p.* INTO v_plan FROM public.subscription_plans p
      JOIN public.user_entitlements ue ON ue.plan_code=p.code WHERE ue.user_id=v_user;
      IF NOT FOUND THEN SELECT * INTO v_plan FROM public.subscription_plans WHERE code='free'; END IF;
      v_expected := v_plan.topup_block_price_usd;
    WHEN 'verified_badge' THEN v_expected := 2.00;
    WHEN 'featured_listing' THEN
      v_duration := (v_meta->>'duration_days')::integer;
      IF v_duration=7 THEN v_expected:=0.50; ELSIF v_duration=30 THEN v_expected:=1.50;
      ELSE RETURN jsonb_build_object('ok',false,'error','Choose a 7 or 30 day promotion'); END IF;
      IF v_meta ? 'listing_draft' THEN
        IF jsonb_typeof(v_meta->'listing_draft') <> 'object'
          OR NULLIF(v_meta->'listing_draft'->>'title','') IS NULL
          OR NULLIF(v_meta->'listing_draft'->>'description','') IS NULL
          OR NULLIF(v_meta->'listing_draft'->>'category','') IS NULL
          OR NULLIF(v_meta->'listing_draft'->>'location','') IS NULL
          OR (v_meta->'listing_draft'->>'price')::numeric <= 0 THEN
          RETURN jsonb_build_object('ok',false,'error','Listing details are incomplete');
        END IF;
      ELSIF NOT EXISTS (SELECT 1 FROM public.products WHERE id=(v_meta->>'listing_id')::uuid AND seller_id=v_user) THEN
        RETURN jsonb_build_object('ok',false,'error','Listing not found or not owned by you');
      END IF;
    ELSE RETURN jsonb_build_object('ok',false,'error','Unsupported payment purpose');
  END CASE;
  IF p_amount IS NULL OR p_amount <> v_expected THEN
    RETURN jsonb_build_object('ok',false,'error','Payment amount does not match the selected option');
  END IF;

  INSERT INTO public.payments (user_id,name,email,amount,currency,method,payment_method,purpose,metadata,status)
  SELECT v_user,COALESCE(full_name,email,''),email,p_amount,'USD','ecocash','ecocash',p_purpose,v_meta,'pending'
  FROM public.profiles WHERE id=v_user RETURNING id INTO v_id;
  RETURN jsonb_build_object('ok',true,'payment_id',v_id,'mode','paynow_mobile');
END $$;

CREATE OR REPLACE FUNCTION public.settle_paid_payment(p_payment_id uuid, p_reference text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_payment public.payments%ROWTYPE; v_result jsonb; v_product_id uuid;
  v_draft jsonb; v_duration integer;
BEGIN
  SELECT * INTO v_payment FROM public.payments
  WHERE id=p_payment_id AND purpose <> 'support_tip' FOR UPDATE;
  IF NOT FOUND OR v_payment.status <> 'pending' THEN
    RETURN jsonb_build_object('ok',false,'error','Payment not found or already settled');
  END IF;
  PERFORM set_config('metups.trusted_payment_settlement','on',true);
  CASE v_payment.purpose
    WHEN 'plan_purchase' THEN
      v_result := public.grant_plan(v_payment.user_id,v_payment.metadata->>'plan_code',NULL);
    WHEN 'extra_listings' THEN
      v_result := public.add_listing_credits(v_payment.user_id,COALESCE(v_payment.metadata->>'timezone','UTC'));
    WHEN 'verified_badge' THEN
      v_result := public.set_verified_seller(v_payment.user_id,true);
    WHEN 'featured_listing' THEN
      v_duration := (v_payment.metadata->>'duration_days')::integer;
      IF v_payment.metadata ? 'listing_draft' THEN
        v_draft := v_payment.metadata->'listing_draft';
        INSERT INTO public.products (seller_id,title,description,price,condition,category,item_type,
          location,shipping_available,tags,is_active,sold)
        VALUES (v_payment.user_id,v_draft->>'title',v_draft->>'description',
          (v_draft->>'price')::numeric,v_draft->>'condition',v_draft->>'category',v_draft->>'item_type',
          v_draft->>'location',COALESCE((v_draft->>'shipping_available')::boolean,false),
          COALESCE(ARRAY(SELECT jsonb_array_elements_text(COALESCE(v_draft->'tags','[]'::jsonb))),'{}'),true,false)
        RETURNING id INTO v_product_id;
        UPDATE public.products SET is_featured=true,
          featured_until=now()+make_interval(days=>v_duration) WHERE id=v_product_id;
        UPDATE public.payments SET metadata=metadata||jsonb_build_object('listing_id',v_product_id)
          WHERE id=p_payment_id;
      ELSE
        v_product_id := (v_payment.metadata->>'listing_id')::uuid;
        UPDATE public.products SET is_featured=true,
          featured_until=now()+make_interval(days=>v_duration)
        WHERE id=v_product_id AND seller_id=v_payment.user_id;
        IF NOT FOUND THEN RAISE EXCEPTION 'LISTING_NOT_FOUND'; END IF;
      END IF;
      v_result := jsonb_build_object('ok',true,'listing_id',v_product_id);
    ELSE RETURN jsonb_build_object('ok',false,'error','Unsupported payment purpose');
  END CASE;
  UPDATE public.payments SET status='verified',provider_status='Paid',provider_reference=COALESCE(p_reference,provider_reference),
    reference_number=COALESCE(p_reference,reference_number),reference=COALESCE(reference,p_reference),verified_at=now()
  WHERE id=p_payment_id;
  RETURN COALESCE(v_result,jsonb_build_object('ok',true));
END $$;

REVOKE ALL ON FUNCTION public.initiate_paid_payment(text,text,numeric,jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.initiate_paid_payment(text,text,numeric,jsonb) TO authenticated;
REVOKE ALL ON FUNCTION public.settle_paid_payment(uuid,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.settle_paid_payment(uuid,text) TO service_role;
-- Admin RPCs use the short-lived hashed-session capability passed as p_token;
-- the dashboard's PostgREST client uses the public anon key as its JWT role.
GRANT EXECUTE ON FUNCTION public.admin_verify_paid_payment(text,uuid,text) TO anon, authenticated;
