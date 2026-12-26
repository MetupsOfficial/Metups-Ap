-- Report actual dashboard session activity and identify dormant admin accounts.
CREATE TABLE IF NOT EXISTS public.mcc_admin_login_activity (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  profile_id uuid NOT NULL,
  admin_name text NOT NULL,
  logged_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS mcc_admin_login_activity_profile_time_idx
  ON public.mcc_admin_login_activity (profile_id, logged_at DESC);
ALTER TABLE public.mcc_admin_login_activity ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.mcc_admin_login_activity FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.admin_mint_session(p_user_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
  v_profile public.profiles%ROWTYPE;
  v_token text;
BEGIN
  IF auth.uid() IS NULL OR auth.uid() IS DISTINCT FROM p_user_id THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Sign in to your Metups account first');
  END IF;
  SELECT * INTO v_profile FROM public.profiles WHERE id = p_user_id;
  IF NOT FOUND OR v_profile.admin_role IS NULL OR COALESCE(v_profile.is_banned, false) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'This account does not have active administrator access');
  END IF;

  v_token := encode(gen_random_bytes(32), 'hex');
  INSERT INTO public.admin_sessions (id, admin_id, profile_id, token_hash, expires_at, created_at)
  VALUES (gen_random_uuid(), NULL, v_profile.id,
          encode(digest(v_token, 'sha256'), 'hex'), now() + interval '8 hours', now());
  INSERT INTO public.mcc_admin_login_activity (profile_id, admin_name)
  VALUES (v_profile.id, COALESCE(v_profile.full_name, v_profile.email, 'Administrator'));
  RETURN jsonb_build_object('ok', true, 'token', v_token,
    'admin', jsonb_build_object('id', v_profile.id, 'name', COALESCE(v_profile.full_name, v_profile.email),
                                'role', v_profile.admin_role, 'email', v_profile.email));
END;
$$;
REVOKE ALL ON FUNCTION public.admin_mint_session(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_mint_session(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.mcc_admin_directory(
  p_token text,
  p_search text DEFAULT '',
  p_status text DEFAULT 'all',
  p_role integer DEFAULT NULL,
  p_page integer DEFAULT 0
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record;
  v_total bigint;
  v_rows jsonb;
  v_search text := lower(btrim(COALESCE(p_search, '')));
  v_status text := COALESCE(NULLIF(p_status, ''), 'all');
  v_page integer := GREATEST(COALESCE(p_page, 0), 0);
  v_offset bigint := GREATEST(COALESCE(p_page, 0), 0)::bigint * 50;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND OR v_admin.admin_role <> 0 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Only a Super Admin can view administrator accounts');
  END IF;
  IF v_status NOT IN ('all', 'active', 'inactive', 'suspended', 'dormant') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Invalid administrator status filter');
  END IF;
  IF p_role IS NOT NULL AND p_role NOT BETWEEN 0 AND 3 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Invalid administrator role filter');
  END IF;

  WITH admin_logins AS (
    SELECT login.profile_id, max(login.logged_at) AS last_admin_login_at
    FROM (
      SELECT profile_id, logged_at FROM public.mcc_admin_login_activity
      UNION ALL
      SELECT COALESCE(s.profile_id, s.admin_id), s.created_at FROM public.admin_sessions s
    ) login
    GROUP BY login.profile_id
  ), directory AS (
    SELECT p.id, p.email, p.full_name AS name, p.admin_role AS role,
      NOT COALESCE(p.is_banned, false) AS is_active,
      COALESCE(p.is_banned, false) AS is_suspended, false AS can_reactivate,
      p.admin_role IS NOT NULL AND NOT COALESCE(p.is_banned, false)
        AND (l.last_admin_login_at IS NULL OR l.last_admin_login_at < now() - interval '90 days') AS is_dormant,
      l.last_admin_login_at AS last_login_at, p.created_at
    FROM public.profiles p
    LEFT JOIN admin_logins l ON l.profile_id = p.id
    WHERE p.admin_role BETWEEN 0 AND 3
    UNION ALL
    SELECT p.id, p.email, p.full_name AS name, d.role, false AS is_active,
      false AS is_suspended, true AS can_reactivate, false AS is_dormant,
      l.last_admin_login_at AS last_login_at, p.created_at
    FROM public.mcc_admin_deactivated_accounts d
    JOIN public.profiles p ON p.id = d.profile_id
    LEFT JOIN admin_logins l ON l.profile_id = p.id
    WHERE p.admin_role IS NULL
  )
  SELECT count(*) INTO v_total
  FROM directory
  WHERE (v_status = 'all'
      OR (v_status = 'active' AND is_active AND NOT is_dormant)
      OR (v_status = 'inactive' AND NOT is_active AND NOT is_suspended)
      OR (v_status = 'suspended' AND is_suspended)
      OR (v_status = 'dormant' AND is_dormant))
    AND (p_role IS NULL OR role = p_role)
    AND (v_search = '' OR lower(COALESCE(name, '') || ' ' || COALESCE(email, '')) LIKE '%' || v_search || '%');

  WITH admin_logins AS (
    SELECT login.profile_id, max(login.logged_at) AS last_admin_login_at
    FROM (
      SELECT profile_id, logged_at FROM public.mcc_admin_login_activity
      UNION ALL
      SELECT COALESCE(s.profile_id, s.admin_id), s.created_at FROM public.admin_sessions s
    ) login
    GROUP BY login.profile_id
  ), directory AS (
    SELECT p.id, p.email, p.full_name AS name, p.admin_role AS role,
      NOT COALESCE(p.is_banned, false) AS is_active,
      COALESCE(p.is_banned, false) AS is_suspended, false AS can_reactivate,
      p.admin_role IS NOT NULL AND NOT COALESCE(p.is_banned, false)
        AND (l.last_admin_login_at IS NULL OR l.last_admin_login_at < now() - interval '90 days') AS is_dormant,
      l.last_admin_login_at AS last_login_at, p.created_at
    FROM public.profiles p
    LEFT JOIN admin_logins l ON l.profile_id = p.id
    WHERE p.admin_role BETWEEN 0 AND 3
    UNION ALL
    SELECT p.id, p.email, p.full_name AS name, d.role, false AS is_active,
      false AS is_suspended, true AS can_reactivate, false AS is_dormant,
      l.last_admin_login_at AS last_login_at, p.created_at
    FROM public.mcc_admin_deactivated_accounts d
    JOIN public.profiles p ON p.id = d.profile_id
    LEFT JOIN admin_logins l ON l.profile_id = p.id
    WHERE p.admin_role IS NULL
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'id', id, 'email', email, 'name', name, 'role', role, 'is_active', is_active,
    'is_suspended', is_suspended, 'is_dormant', is_dormant, 'can_reactivate', can_reactivate,
    'last_login_at', to_char(last_login_at, 'DD Mon YYYY HH24:MI'),
    'created_at', to_char(created_at, 'DD Mon YYYY')
  ) ORDER BY role, is_active DESC, is_dormant, lower(COALESCE(name, email, ''))), '[]'::jsonb)
  INTO v_rows
  FROM (
    SELECT * FROM directory
    WHERE (v_status = 'all'
        OR (v_status = 'active' AND is_active AND NOT is_dormant)
        OR (v_status = 'inactive' AND NOT is_active AND NOT is_suspended)
        OR (v_status = 'suspended' AND is_suspended)
        OR (v_status = 'dormant' AND is_dormant))
      AND (p_role IS NULL OR role = p_role)
      AND (v_search = '' OR lower(COALESCE(name, '') || ' ' || COALESCE(email, '')) LIKE '%' || v_search || '%')
    ORDER BY role, is_active DESC, is_dormant, lower(COALESCE(name, email, ''))
    LIMIT 50 OFFSET v_offset
  ) page;

  RETURN jsonb_build_object('ok', true, 'admins', v_rows, 'total', v_total, 'page', v_page, 'page_size', 50);
END;
$$;
REVOKE ALL ON FUNCTION public.mcc_admin_directory(text, text, text, integer, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mcc_admin_directory(text, text, text, integer, integer) TO anon, authenticated;
