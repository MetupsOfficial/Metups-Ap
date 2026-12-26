-- Export the filtered grant inventory with its latest attestation for compliance records.
CREATE OR REPLACE FUNCTION public.mcc_export_admin_access_review(
  p_token text,
  p_status text DEFAULT 'all',
  p_search text DEFAULT ''
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record;
  v_status text := COALESCE(NULLIF(p_status, ''), 'all');
  v_search text := lower(btrim(COALESCE(p_search, '')));
  v_total bigint;
  v_rows jsonb;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND OR v_admin.admin_role <> 0 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Only a Super Admin can export department access reviews');
  END IF;
  IF v_status NOT IN ('all', 'expired', 'expiring', 'scheduled', 'ongoing', 'unreviewed', 'review_due') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Invalid access review filter');
  END IF;

  WITH grants AS (
    SELECT p.full_name, p.email, mp.department, mp.can_read, mp.can_create, mp.can_update, mp.can_delete,
      mp.expires_at, latest.reviewed_at, latest.reviewer_name, latest.decision, latest.reason,
      CASE WHEN mp.expires_at IS NULL THEN 'ongoing'
           WHEN mp.expires_at <= now() THEN 'expired'
           WHEN mp.expires_at <= now() + interval '30 days' THEN 'expiring'
           ELSE 'scheduled' END AS access_state,
      CASE WHEN latest.reviewed_at IS NULL OR latest.reviewed_at < mp.updated_at THEN 'unreviewed'
           WHEN latest.reviewed_at < now() - interval '90 days' THEN 'review_due'
           ELSE 'reviewed' END AS review_state
    FROM public.mcc_admin_permissions mp
    JOIN public.profiles p ON p.id = mp.admin_id
    LEFT JOIN LATERAL (
      SELECT e.reviewed_at, e.reviewer_name, e.decision, e.reason
      FROM public.mcc_admin_access_review_events e
      WHERE e.target_admin_id = mp.admin_id AND e.department = mp.department
      ORDER BY e.reviewed_at DESC LIMIT 1
    ) latest ON true
    WHERE p.admin_role BETWEEN 1 AND 3 AND NOT COALESCE(p.is_banned, false)
      AND (v_search = '' OR lower(COALESCE(p.full_name, '') || ' ' || COALESCE(p.email, '')) LIKE '%' || v_search || '%'
           OR lower(mp.department) LIKE '%' || v_search || '%')
  )
  SELECT count(*) INTO v_total FROM grants
  WHERE ((v_status IN ('all', 'unreviewed', 'review_due') AND (v_status = 'all' OR review_state = v_status))
      OR (v_status NOT IN ('unreviewed', 'review_due') AND (v_status = 'all' OR access_state = v_status)));

  WITH grants AS (
    SELECT COALESCE(p.full_name, p.email, 'Administrator') AS admin_name, p.email, mp.department,
      mp.can_read, mp.can_create, mp.can_update, mp.can_delete, mp.expires_at,
      latest.reviewed_at, latest.reviewer_name, latest.decision, latest.reason,
      CASE WHEN mp.expires_at IS NULL THEN 'ongoing'
           WHEN mp.expires_at <= now() THEN 'expired'
           WHEN mp.expires_at <= now() + interval '30 days' THEN 'expiring'
           ELSE 'scheduled' END AS access_state,
      CASE WHEN latest.reviewed_at IS NULL OR latest.reviewed_at < mp.updated_at THEN 'unreviewed'
           WHEN latest.reviewed_at < now() - interval '90 days' THEN 'review_due'
           ELSE 'reviewed' END AS review_state
    FROM public.mcc_admin_permissions mp
    JOIN public.profiles p ON p.id = mp.admin_id
    LEFT JOIN LATERAL (
      SELECT e.reviewed_at, e.reviewer_name, e.decision, e.reason
      FROM public.mcc_admin_access_review_events e
      WHERE e.target_admin_id = mp.admin_id AND e.department = mp.department
      ORDER BY e.reviewed_at DESC LIMIT 1
    ) latest ON true
    WHERE p.admin_role BETWEEN 1 AND 3 AND NOT COALESCE(p.is_banned, false)
      AND (v_search = '' OR lower(COALESCE(p.full_name, '') || ' ' || COALESCE(p.email, '')) LIKE '%' || v_search || '%'
           OR lower(mp.department) LIKE '%' || v_search || '%')
  )
  SELECT COALESCE(jsonb_agg(row_to_json(page) ORDER BY page.admin_name, page.department), '[]'::jsonb)
  INTO v_rows
  FROM (
    SELECT admin_name, email, department,
      can_read, can_create, can_update, can_delete, expires_at,
      access_state, review_state, reviewed_at, reviewer_name, decision, reason
    FROM grants
    WHERE ((v_status IN ('all', 'unreviewed', 'review_due') AND (v_status = 'all' OR review_state = v_status))
        OR (v_status NOT IN ('unreviewed', 'review_due') AND (v_status = 'all' OR access_state = v_status)))
    ORDER BY admin_name, department
    LIMIT 10000
  ) page;
  RETURN jsonb_build_object('ok', true, 'rows', v_rows, 'total', v_total, 'export_limited', v_total > 10000);
END;
$$;
REVOKE ALL ON FUNCTION public.mcc_export_admin_access_review(text, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mcc_export_admin_access_review(text, text, text) TO anon, authenticated;
