-- Give Super Admins a paginated view of department grants that need review.
CREATE INDEX IF NOT EXISTS mcc_admin_permissions_expires_review_idx
  ON public.mcc_admin_permissions (expires_at)
  WHERE expires_at IS NOT NULL;

CREATE OR REPLACE FUNCTION public.mcc_admin_access_review(
  p_token text,
  p_status text DEFAULT 'all',
  p_search text DEFAULT '',
  p_page integer DEFAULT 0
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record;
  v_total integer;
  v_rows jsonb;
  v_summary jsonb;
  v_status text := COALESCE(NULLIF(p_status, ''), 'all');
  v_search text := lower(btrim(COALESCE(p_search, '')));
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND OR v_admin.admin_role <> 0 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Only a Super Admin can review department access');
  END IF;
  IF v_status NOT IN ('all', 'expired', 'expiring', 'scheduled', 'ongoing') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Invalid access review filter');
  END IF;

  WITH grants AS (
    SELECT mp.admin_id, p.full_name, p.email, mp.department,
      mp.can_read, mp.can_create, mp.can_update, mp.can_delete, mp.expires_at,
      CASE
        WHEN mp.expires_at IS NULL THEN 'ongoing'
        WHEN mp.expires_at <= now() THEN 'expired'
        WHEN mp.expires_at <= now() + interval '30 days' THEN 'expiring'
        ELSE 'scheduled'
      END AS access_state
    FROM public.mcc_admin_permissions mp
    JOIN public.profiles p ON p.id = mp.admin_id
    WHERE p.admin_role IS NOT NULL
      AND (v_search = '' OR lower(COALESCE(p.full_name, '') || ' ' || COALESCE(p.email, '')) LIKE '%' || v_search || '%'
           OR lower(mp.department) LIKE '%' || v_search || '%')
  )
  SELECT count(*) INTO v_total FROM grants
  WHERE v_status = 'all' OR access_state = v_status;

  WITH grants AS (
    SELECT mp.expires_at,
      CASE
        WHEN mp.expires_at IS NULL THEN 'ongoing'
        WHEN mp.expires_at <= now() THEN 'expired'
        WHEN mp.expires_at <= now() + interval '30 days' THEN 'expiring'
        ELSE 'scheduled'
      END AS access_state
    FROM public.mcc_admin_permissions mp
    JOIN public.profiles p ON p.id = mp.admin_id
    WHERE p.admin_role IS NOT NULL
  )
  SELECT jsonb_build_object(
    'total', count(*),
    'expired', count(*) FILTER (WHERE access_state = 'expired'),
    'expiring', count(*) FILTER (WHERE access_state = 'expiring'),
    'scheduled', count(*) FILTER (WHERE access_state = 'scheduled'),
    'ongoing', count(*) FILTER (WHERE access_state = 'ongoing')
  ) INTO v_summary
  FROM grants;

  WITH grants AS (
    SELECT mp.admin_id, p.full_name, p.email, mp.department,
      mp.can_read, mp.can_create, mp.can_update, mp.can_delete, mp.expires_at,
      CASE
        WHEN mp.expires_at IS NULL THEN 'ongoing'
        WHEN mp.expires_at <= now() THEN 'expired'
        WHEN mp.expires_at <= now() + interval '30 days' THEN 'expiring'
        ELSE 'scheduled'
      END AS access_state
    FROM public.mcc_admin_permissions mp
    JOIN public.profiles p ON p.id = mp.admin_id
    WHERE p.admin_role IS NOT NULL
      AND (v_search = '' OR lower(COALESCE(p.full_name, '') || ' ' || COALESCE(p.email, '')) LIKE '%' || v_search || '%'
           OR lower(mp.department) LIKE '%' || v_search || '%')
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'admin_id', admin_id,
    'admin_name', COALESCE(full_name, email, 'Administrator'),
    'email', email,
    'department', department,
    'read', can_read,
    'create', can_create,
    'update', can_update,
    'delete', can_delete,
    'expires_at', expires_at,
    'state', access_state
  ) ORDER BY CASE access_state WHEN 'expired' THEN 0 WHEN 'expiring' THEN 1 WHEN 'scheduled' THEN 2 ELSE 3 END,
             expires_at NULLS LAST, lower(COALESCE(full_name, email, ''))), '[]'::jsonb)
  INTO v_rows
  FROM (
    SELECT * FROM grants
    WHERE v_status = 'all' OR access_state = v_status
    ORDER BY CASE access_state WHEN 'expired' THEN 0 WHEN 'expiring' THEN 1 WHEN 'scheduled' THEN 2 ELSE 3 END,
             expires_at NULLS LAST, lower(COALESCE(full_name, email, ''))
    LIMIT 50 OFFSET GREATEST(COALESCE(p_page, 0), 0) * 50
  ) page;

  RETURN jsonb_build_object('ok', true, 'rows', v_rows, 'total', v_total, 'summary', v_summary,
                            'page', GREATEST(COALESCE(p_page, 0), 0), 'page_size', 50);
END;
$$;

REVOKE ALL ON FUNCTION public.mcc_admin_access_review(text, text, text, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mcc_admin_access_review(text, text, text, integer) TO anon, authenticated;
