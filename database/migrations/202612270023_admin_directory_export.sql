-- Export the filtered administrator roster with its retained admin login history.
CREATE OR REPLACE FUNCTION public.mcc_export_admin_directory(
  p_token text,
  p_search text DEFAULT '',
  p_status text DEFAULT 'all',
  p_role integer DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record;
  v_search text := lower(btrim(COALESCE(p_search, '')));
  v_status text := COALESCE(NULLIF(p_status, ''), 'all');
  v_total bigint;
  v_rows jsonb;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND OR v_admin.admin_role <> 0 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Only a Super Admin can export administrator accounts');
  END IF;
  IF v_status NOT IN ('all', 'active', 'inactive', 'suspended', 'dormant') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Invalid administrator status filter');
  END IF;
  IF p_role IS NOT NULL AND p_role NOT BETWEEN 0 AND 3 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Invalid administrator role filter');
  END IF;

  WITH logins AS (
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
    FROM public.profiles p LEFT JOIN logins l ON l.profile_id = p.id
    WHERE p.admin_role BETWEEN 0 AND 3
    UNION ALL
    SELECT p.id, p.email, p.full_name AS name, d.role, false, false, true, false,
      l.last_admin_login_at, p.created_at
    FROM public.mcc_admin_deactivated_accounts d
    JOIN public.profiles p ON p.id = d.profile_id
    LEFT JOIN logins l ON l.profile_id = p.id
    WHERE p.admin_role IS NULL
  )
  SELECT count(*) INTO v_total FROM directory
  WHERE (v_status = 'all'
      OR (v_status = 'active' AND is_active AND NOT is_dormant)
      OR (v_status = 'inactive' AND NOT is_active AND NOT is_suspended)
      OR (v_status = 'suspended' AND is_suspended)
      OR (v_status = 'dormant' AND is_dormant))
    AND (p_role IS NULL OR role = p_role)
    AND (v_search = '' OR lower(COALESCE(name, '') || ' ' || COALESCE(email, '')) LIKE '%' || v_search || '%');

  WITH logins AS (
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
    FROM public.profiles p LEFT JOIN logins l ON l.profile_id = p.id
    WHERE p.admin_role BETWEEN 0 AND 3
    UNION ALL
    SELECT p.id, p.email, p.full_name AS name, d.role, false, false, true, false,
      l.last_admin_login_at, p.created_at
    FROM public.mcc_admin_deactivated_accounts d
    JOIN public.profiles p ON p.id = d.profile_id
    LEFT JOIN logins l ON l.profile_id = p.id
    WHERE p.admin_role IS NULL
  )
  SELECT COALESCE(jsonb_agg(row_to_json(roster) ORDER BY roster.role, lower(COALESCE(roster.name, roster.email, ''))), '[]'::jsonb)
  INTO v_rows
  FROM (
    SELECT id, name, email, role, is_active, is_suspended, is_dormant, can_reactivate,
      last_login_at, created_at
    FROM directory
    WHERE (v_status = 'all'
        OR (v_status = 'active' AND is_active AND NOT is_dormant)
        OR (v_status = 'inactive' AND NOT is_active AND NOT is_suspended)
        OR (v_status = 'suspended' AND is_suspended)
        OR (v_status = 'dormant' AND is_dormant))
      AND (p_role IS NULL OR role = p_role)
      AND (v_search = '' OR lower(COALESCE(name, '') || ' ' || COALESCE(email, '')) LIKE '%' || v_search || '%')
    ORDER BY role, lower(COALESCE(name, email, ''))
    LIMIT 10000
  ) roster;
  RETURN jsonb_build_object('ok', true, 'admins', v_rows, 'total', v_total, 'export_limited', v_total > 10000);
END;
$$;
REVOKE ALL ON FUNCTION public.mcc_export_admin_directory(text, text, text, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mcc_export_admin_directory(text, text, text, integer) TO anon, authenticated;
