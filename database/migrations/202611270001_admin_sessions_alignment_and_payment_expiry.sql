-- Align admin RPC sessions with the supplied production schema, which stores
-- SHA-256 token hashes in admin_sessions and uses profiles.is_admin.
CREATE EXTENSION IF NOT EXISTS pgcrypto;

ALTER TABLE public.admin_users
  ADD COLUMN IF NOT EXISTS profile_id uuid REFERENCES public.profiles(id) ON DELETE CASCADE;
ALTER TABLE public.admin_users ADD COLUMN IF NOT EXISTS last_login_at timestamptz;
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public'
    AND table_name='admin_users' AND column_name='last_login') THEN
    EXECUTE 'UPDATE public.admin_users SET last_login_at=COALESCE(last_login_at,last_login)';
  END IF;
END $$;
CREATE UNIQUE INDEX IF NOT EXISTS admin_users_profile_id_unique
  ON public.admin_users(profile_id) WHERE profile_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS public.admin_sessions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  admin_id uuid NOT NULL REFERENCES public.admin_users(id) ON DELETE CASCADE,
  token_hash text NOT NULL UNIQUE,
  expires_at timestamptz NOT NULL DEFAULT (now() + interval '8 hours'),
  created_at timestamptz NOT NULL DEFAULT now(),
  ip_address text
);
ALTER TABLE public.admin_sessions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.admin_sessions FROM anon, authenticated;

UPDATE public.admin_users au
SET profile_id = p.id
FROM public.profiles p
WHERE au.profile_id IS NULL
  AND lower(trim(au.email)) = lower(trim(p.email));

UPDATE public.profiles p
SET is_admin = true
FROM public.admin_users au
WHERE au.profile_id = p.id AND au.is_active = true;

CREATE OR REPLACE FUNCTION public._admin_check_token(p_token text)
RETURNS TABLE (admin_id uuid, admin_role smallint, admin_name text)
LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  SELECT au.id, au.role::smallint, au.name
  FROM public.admin_sessions s
  JOIN public.admin_users au ON au.id = s.admin_id
  WHERE s.token_hash = encode(digest(p_token, 'sha256'), 'hex')
    AND s.expires_at > now()
    AND au.is_active = true
$$;

CREATE OR REPLACE FUNCTION public.admin_issue_session_from_account()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin public.admin_users%ROWTYPE;
  v_token text := encode(gen_random_bytes(32), 'hex');
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Sign in to your Metups account first');
  END IF;

  SELECT au.* INTO v_admin
  FROM public.admin_users au
  JOIN public.profiles p ON p.id = au.profile_id
  WHERE p.id = auth.uid() AND p.is_admin = true AND au.is_active = true;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'This account does not have administrator access');
  END IF;

  INSERT INTO public.admin_sessions (admin_id, token_hash, expires_at)
  VALUES (v_admin.id, encode(digest(v_token, 'sha256'), 'hex'), now() + interval '8 hours');
  UPDATE public.admin_users SET last_login_at = now() WHERE id = v_admin.id;

  INSERT INTO public.audit_log (admin_id, action, details)
  VALUES (v_admin.id, 'account_admin_session_issued', jsonb_build_object('profile_id', auth.uid()));

  RETURN jsonb_build_object('ok', true, 'token', v_token, 'admin',
    jsonb_build_object('id',v_admin.id,'name',v_admin.name,'role',v_admin.role,'email',v_admin.email));
END $$;

CREATE OR REPLACE FUNCTION public.admin_logout(p_token text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_admin record;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  DELETE FROM public.admin_sessions
  WHERE token_hash = encode(digest(p_token, 'sha256'), 'hex');
  IF FOUND AND v_admin.admin_id IS NOT NULL THEN
    INSERT INTO public.audit_log (admin_id, action) VALUES (v_admin.admin_id, 'logout');
  END IF;
  RETURN jsonb_build_object('ok', true);
END $$;

CREATE OR REPLACE FUNCTION public.admin_manage_admins(
  p_token text, p_action text, p_target jsonb DEFAULT '{}'::jsonb
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_adm record; v_admins jsonb; v_new_id uuid; v_profile_id uuid;
BEGIN
  SELECT * INTO v_adm FROM public._admin_check_token(p_token);
  IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'error','Unauthorized'); END IF;
  IF p_action='list' THEN
    SELECT jsonb_agg(row_to_json(r)) INTO v_admins FROM (
      SELECT id,email,name,role,is_active,
        to_char(last_login_at,'DD Mon YYYY HH24:MI') AS last_login_at,
        to_char(created_at,'DD Mon YYYY') AS created_at
      FROM public.admin_users ORDER BY role,created_at
    ) r;
    RETURN jsonb_build_object('ok',true,'admins',COALESCE(v_admins,'[]'::jsonb));
  ELSIF p_action='create' THEN
    IF v_adm.admin_role>0 THEN RETURN jsonb_build_object('ok',false,'error','Only Super Admins can grant admin access'); END IF;
    SELECT id INTO v_profile_id FROM public.profiles WHERE lower(trim(email))=lower(trim(p_target->>'email'));
    IF v_profile_id IS NULL THEN RETURN jsonb_build_object('ok',false,'error','This person must create a Metups account first'); END IF;
    IF EXISTS (SELECT 1 FROM public.admin_users WHERE profile_id=v_profile_id) THEN
      RETURN jsonb_build_object('ok',false,'error','This Metups account already has an admin record');
    END IF;
    INSERT INTO public.admin_users (email,name,password_hash,role,profile_id)
    VALUES (lower(trim(p_target->>'email')),
      COALESCE(NULLIF(trim(p_target->>'name'),''),split_part(p_target->>'email','@',1)),
      crypt(encode(gen_random_bytes(32),'hex'),gen_salt('bf')),
      COALESCE((p_target->>'role')::smallint,1),v_profile_id) RETURNING id INTO v_new_id;
    UPDATE public.profiles SET is_admin=true WHERE id=v_profile_id;
    INSERT INTO public.audit_log (admin_id,action,target_id,details)
    VALUES (v_adm.admin_id,'grant_admin_access',v_new_id::text,jsonb_build_object('profile_id',v_profile_id));
    RETURN jsonb_build_object('ok',true);
  ELSIF p_action='update_role' THEN
    IF v_adm.admin_role>0 THEN RETURN jsonb_build_object('ok',false,'error','Only Super Admins can change roles'); END IF;
    UPDATE public.admin_users SET role=(p_target->>'role')::smallint
      WHERE id=(p_target->>'id')::uuid AND role>0;
    RETURN jsonb_build_object('ok',true);
  ELSIF p_action='deactivate' THEN
    IF v_adm.admin_role>0 THEN RETURN jsonb_build_object('ok',false,'error','Only Super Admins can remove accounts'); END IF;
    UPDATE public.admin_users SET is_active=false
      WHERE id=(p_target->>'id')::uuid AND role>0 RETURNING profile_id INTO v_profile_id;
    IF v_profile_id IS NOT NULL THEN
      UPDATE public.profiles SET is_admin=false WHERE id=v_profile_id;
      DELETE FROM public.admin_sessions WHERE admin_id=(p_target->>'id')::uuid;
    END IF;
    RETURN jsonb_build_object('ok',true);
  END IF;
  RETURN jsonb_build_object('ok',false,'error','Unknown action');
END $$;

REVOKE ALL ON FUNCTION public._admin_check_token(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._admin_check_token(text) TO service_role;
REVOKE ALL ON FUNCTION public.admin_issue_session_from_account() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_issue_session_from_account() TO authenticated;
REVOKE ALL ON FUNCTION public.admin_logout(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_logout(text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_manage_admins(text,text,jsonb) TO anon, authenticated;

-- The top-up lifetime is a local calendar week, calculated for the buyer's
-- IANA zone and stored as an absolute timestamp. The zone is supplied in the
-- verified payment metadata at settlement time.
ALTER TABLE public.user_entitlements
  ADD COLUMN IF NOT EXISTS topup_timezone text NOT NULL DEFAULT 'UTC';

CREATE OR REPLACE FUNCTION public.add_listing_credits(p_user_id uuid, p_timezone text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_plan public.subscription_plans%ROWTYPE; v_ent public.user_entitlements%ROWTYPE;
  v_tz text; v_expiry timestamptz;
BEGIN
  IF NOT COALESCE((SELECT enabled FROM public.feature_flags WHERE key='listing_limits'),false) THEN
    RAISE EXCEPTION 'LISTING_LIMITS_DISABLED' USING ERRCODE = 'P0001';
  END IF;
  INSERT INTO public.user_entitlements (user_id) VALUES (p_user_id) ON CONFLICT DO NOTHING;
  SELECT * INTO v_ent FROM public.user_entitlements WHERE user_id=p_user_id FOR UPDATE;
  IF v_ent.topup_credits_remaining > 0 AND v_ent.topup_expires_at > now() THEN
    RAISE EXCEPTION 'TOPUP_STILL_ACTIVE' USING ERRCODE = 'P0001';
  END IF;
  SELECT * INTO v_plan FROM public.subscription_plans WHERE code=v_ent.plan_code;
  SELECT name INTO v_tz FROM pg_timezone_names WHERE name=p_timezone;
  v_tz := COALESCE(v_tz, 'UTC');
  v_expiry := ((now() AT TIME ZONE v_tz) + interval '7 days') AT TIME ZONE v_tz;
  UPDATE public.user_entitlements SET topup_credits_remaining=v_plan.topup_block_size,
    topup_expires_at=v_expiry, topup_timezone=v_tz, updated_at=now()
  WHERE user_id=p_user_id;
  RETURN jsonb_build_object('ok',true,'credits',v_plan.topup_block_size,
    'expires_at',v_expiry,'timezone',v_tz);
END $$;

REVOKE ALL ON FUNCTION public.add_listing_credits(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.add_listing_credits(uuid,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.add_listing_credits(uuid,text) TO service_role;
