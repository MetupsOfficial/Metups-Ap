-- Let Super Admins record periodic retain/revoke decisions for each department grant.
CREATE TABLE IF NOT EXISTS public.mcc_admin_access_review_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  target_admin_id uuid NOT NULL,
  target_admin_name text NOT NULL,
  department text NOT NULL,
  decision text NOT NULL CHECK (decision IN ('retain', 'revoke')),
  reason text NOT NULL,
  permission_snapshot jsonb NOT NULL,
  reviewer_id uuid,
  reviewer_name text NOT NULL,
  reviewed_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS mcc_admin_access_review_events_latest_idx
  ON public.mcc_admin_access_review_events (target_admin_id, department, reviewed_at DESC);
ALTER TABLE public.mcc_admin_access_review_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.mcc_admin_access_review_events FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.mcc_review_admin_access(
  p_token text,
  p_admin_id uuid,
  p_department text,
  p_decision text,
  p_reason text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_reviewer record;
  v_admin record;
  v_grant public.mcc_admin_permissions%ROWTYPE;
  v_reason text := btrim(COALESCE(p_reason, ''));
  v_snapshot jsonb;
BEGIN
  SELECT * INTO v_reviewer FROM public._admin_check_token(p_token);
  IF NOT FOUND OR v_reviewer.admin_role <> 0 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Only a Super Admin can review department access');
  END IF;
  IF COALESCE(p_decision, '') NOT IN ('retain', 'revoke') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Choose retain or revoke');
  END IF;
  IF length(v_reason) < 8 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Enter a review reason of at least 8 characters');
  END IF;

  SELECT p.id, COALESCE(p.full_name, p.email) AS name
  INTO v_admin
  FROM public.profiles p
  WHERE p.id = p_admin_id AND p.admin_role BETWEEN 1 AND 3 AND NOT COALESCE(p.is_banned, false);
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Active administrator not found');
  END IF;

  SELECT * INTO v_grant
  FROM public.mcc_admin_permissions
  WHERE admin_id = p_admin_id AND department = p_department
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'This department grant no longer exists; refresh the review list');
  END IF;

  v_snapshot := jsonb_build_object(
    'read', v_grant.can_read, 'create', v_grant.can_create,
    'update', v_grant.can_update, 'delete', v_grant.can_delete,
    'expires_at', v_grant.expires_at
  );
  INSERT INTO public.mcc_admin_access_review_events
    (target_admin_id, target_admin_name, department, decision, reason,
     permission_snapshot, reviewer_id, reviewer_name)
  VALUES
    (p_admin_id, v_admin.name, p_department, p_decision, v_reason, v_snapshot,
     v_reviewer.admin_id, v_reviewer.admin_name);

  IF p_decision = 'revoke' THEN
    DELETE FROM public.mcc_admin_permissions
    WHERE admin_id = p_admin_id AND department = p_department;
  END IF;

  INSERT INTO public.audit_log (admin_id, admin_name, action, target_type, target_id, details)
  VALUES (v_reviewer.admin_id, v_reviewer.admin_name, 'admin_access_review', 'profile', p_admin_id::text,
    jsonb_build_object('department', p_department, 'decision', p_decision, 'reason', v_reason,
                       'permissions', v_snapshot));
  RETURN jsonb_build_object('ok', true, 'decision', p_decision);
END;
$$;
REVOKE ALL ON FUNCTION public.mcc_review_admin_access(text, uuid, text, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mcc_review_admin_access(text, uuid, text, text, text) TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.mcc_admin_access_review(
  p_token text,
  p_status text DEFAULT 'all',
  p_search text DEFAULT '',
  p_page integer DEFAULT 0
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record;
  v_total bigint;
  v_rows jsonb;
  v_summary jsonb;
  v_status text := COALESCE(NULLIF(p_status, ''), 'all');
  v_search text := lower(btrim(COALESCE(p_search, '')));
  v_page integer := GREATEST(COALESCE(p_page, 0), 0);
  v_offset bigint := GREATEST(COALESCE(p_page, 0), 0)::bigint * 50;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND OR v_admin.admin_role <> 0 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Only a Super Admin can review department access');
  END IF;
  IF v_status NOT IN ('all', 'expired', 'expiring', 'scheduled', 'ongoing', 'unreviewed', 'review_due') THEN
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
      END AS access_state,
      latest.decision AS last_decision, latest.reviewed_at,
      CASE
        WHEN latest.reviewed_at IS NULL OR latest.reviewed_at < mp.updated_at THEN 'unreviewed'
        WHEN latest.reviewed_at < now() - interval '90 days' THEN 'review_due'
        ELSE 'reviewed'
      END AS review_state
    FROM public.mcc_admin_permissions mp
    JOIN public.profiles p ON p.id = mp.admin_id
    LEFT JOIN LATERAL (
      SELECT event.decision, event.reviewed_at
      FROM public.mcc_admin_access_review_events event
      WHERE event.target_admin_id = mp.admin_id AND event.department = mp.department
      ORDER BY event.reviewed_at DESC LIMIT 1
    ) latest ON true
    WHERE p.admin_role BETWEEN 1 AND 3 AND NOT COALESCE(p.is_banned, false)
      AND (v_search = '' OR lower(COALESCE(p.full_name, '') || ' ' || COALESCE(p.email, '')) LIKE '%' || v_search || '%'
           OR lower(mp.department) LIKE '%' || v_search || '%')
  )
  SELECT count(*) INTO v_total FROM grants
  WHERE v_status IN ('all', 'unreviewed', 'review_due') AND (v_status = 'all' OR review_state = v_status)
     OR v_status NOT IN ('unreviewed', 'review_due') AND (v_status = 'all' OR access_state = v_status);

  WITH grants AS (
    SELECT mp.expires_at,
      CASE WHEN mp.expires_at IS NULL THEN 'ongoing'
           WHEN mp.expires_at <= now() THEN 'expired'
           WHEN mp.expires_at <= now() + interval '30 days' THEN 'expiring'
           ELSE 'scheduled' END AS access_state,
      latest.reviewed_at,
      CASE WHEN latest.reviewed_at IS NULL OR latest.reviewed_at < mp.updated_at THEN 'unreviewed'
           WHEN latest.reviewed_at < now() - interval '90 days' THEN 'review_due'
           ELSE 'reviewed' END AS review_state
    FROM public.mcc_admin_permissions mp
    JOIN public.profiles p ON p.id = mp.admin_id
    LEFT JOIN LATERAL (
      SELECT event.reviewed_at FROM public.mcc_admin_access_review_events event
      WHERE event.target_admin_id = mp.admin_id AND event.department = mp.department
      ORDER BY event.reviewed_at DESC LIMIT 1
    ) latest ON true
    WHERE p.admin_role BETWEEN 1 AND 3 AND NOT COALESCE(p.is_banned, false)
  )
  SELECT jsonb_build_object(
    'total', count(*),
    'expired', count(*) FILTER (WHERE access_state = 'expired'),
    'expiring', count(*) FILTER (WHERE access_state = 'expiring'),
    'scheduled', count(*) FILTER (WHERE access_state = 'scheduled'),
    'ongoing', count(*) FILTER (WHERE access_state = 'ongoing'),
    'unreviewed', count(*) FILTER (WHERE review_state = 'unreviewed'),
    'review_due', count(*) FILTER (WHERE review_state = 'review_due')
  ) INTO v_summary FROM grants;

  WITH grants AS (
    SELECT mp.admin_id, p.full_name, p.email, mp.department,
      mp.can_read, mp.can_create, mp.can_update, mp.can_delete, mp.expires_at,
      CASE WHEN mp.expires_at IS NULL THEN 'ongoing'
           WHEN mp.expires_at <= now() THEN 'expired'
           WHEN mp.expires_at <= now() + interval '30 days' THEN 'expiring'
           ELSE 'scheduled' END AS access_state,
      latest.decision AS last_decision, latest.reviewed_at,
      CASE WHEN latest.reviewed_at IS NULL OR latest.reviewed_at < mp.updated_at THEN 'unreviewed'
           WHEN latest.reviewed_at < now() - interval '90 days' THEN 'review_due'
           ELSE 'reviewed' END AS review_state
    FROM public.mcc_admin_permissions mp
    JOIN public.profiles p ON p.id = mp.admin_id
    LEFT JOIN LATERAL (
      SELECT event.decision, event.reviewed_at
      FROM public.mcc_admin_access_review_events event
      WHERE event.target_admin_id = mp.admin_id AND event.department = mp.department
      ORDER BY event.reviewed_at DESC LIMIT 1
    ) latest ON true
    WHERE p.admin_role BETWEEN 1 AND 3 AND NOT COALESCE(p.is_banned, false)
      AND (v_search = '' OR lower(COALESCE(p.full_name, '') || ' ' || COALESCE(p.email, '')) LIKE '%' || v_search || '%'
           OR lower(mp.department) LIKE '%' || v_search || '%')
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'admin_id', admin_id, 'admin_name', COALESCE(full_name, email, 'Administrator'), 'email', email,
    'department', department, 'read', can_read, 'create', can_create, 'update', can_update,
    'delete', can_delete, 'expires_at', expires_at, 'state', access_state,
    'review_state', review_state, 'last_decision', last_decision, 'reviewed_at', reviewed_at
  ) ORDER BY CASE review_state WHEN 'unreviewed' THEN 0 WHEN 'review_due' THEN 1 ELSE 2 END,
             CASE access_state WHEN 'expired' THEN 0 WHEN 'expiring' THEN 1 WHEN 'scheduled' THEN 2 ELSE 3 END,
             expires_at NULLS LAST, lower(COALESCE(full_name, email, ''))), '[]'::jsonb)
  INTO v_rows
  FROM (
    SELECT * FROM grants
    WHERE (v_status IN ('all', 'unreviewed', 'review_due') AND (v_status = 'all' OR review_state = v_status))
       OR (v_status NOT IN ('unreviewed', 'review_due') AND (v_status = 'all' OR access_state = v_status))
    ORDER BY CASE review_state WHEN 'unreviewed' THEN 0 WHEN 'review_due' THEN 1 ELSE 2 END,
             CASE access_state WHEN 'expired' THEN 0 WHEN 'expiring' THEN 1 WHEN 'scheduled' THEN 2 ELSE 3 END,
             expires_at NULLS LAST, lower(COALESCE(full_name, email, ''))
    LIMIT 50 OFFSET v_offset
  ) page;

  RETURN jsonb_build_object('ok', true, 'rows', v_rows, 'total', v_total, 'summary', v_summary,
                            'page', v_page, 'page_size', 50);
END;
$$;
REVOKE ALL ON FUNCTION public.mcc_admin_access_review(text, text, text, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mcc_admin_access_review(text, text, text, integer) TO anon, authenticated;
