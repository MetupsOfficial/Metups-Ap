-- Allow department grants to expire and enforce expiry across admin RPCs.
ALTER TABLE public.mcc_admin_permissions
  ADD COLUMN IF NOT EXISTS expires_at timestamptz;

CREATE OR REPLACE FUNCTION public.mcc_can_access(p_token text, p_department text, p_action text)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_admin record;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF v_admin.admin_id IS NULL THEN RETURN false; END IF;
  IF v_admin.admin_role = 0 THEN RETURN true; END IF;
  RETURN EXISTS (
    SELECT 1 FROM public.mcc_admin_permissions p
    WHERE p.admin_id = v_admin.admin_id AND p.department = p_department
      AND (p.expires_at IS NULL OR p.expires_at > now())
      AND CASE p_action
        WHEN 'read' THEN p.can_read
        WHEN 'create' THEN p.can_create
        WHEN 'update' THEN p.can_update
        WHEN 'delete' THEN p.can_delete
        ELSE false
      END
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.mcc_get_my_permissions(p_token text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_admin record;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF v_admin.admin_id IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'Unauthorized'); END IF;
  IF v_admin.admin_role = 0 THEN RETURN jsonb_build_object('ok', true, 'super_admin', true, 'permissions', '[]'::jsonb); END IF;
  RETURN jsonb_build_object('ok', true, 'super_admin', false, 'permissions', COALESCE((
    SELECT jsonb_agg(jsonb_build_object(
      'department', department, 'read', can_read, 'create', can_create,
      'update', can_update, 'delete', can_delete, 'expires_at', expires_at
    ) ORDER BY department)
    FROM public.mcc_admin_permissions
    WHERE admin_id = v_admin.admin_id AND (expires_at IS NULL OR expires_at > now())
  ), '[]'::jsonb));
END;
$$;

CREATE OR REPLACE FUNCTION public.mcc_get_admin_permissions(p_token text, p_admin_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_admin record;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF v_admin.admin_id IS NULL OR v_admin.admin_role <> 0 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Only a Super Admin can view MCC access');
  END IF;
  RETURN jsonb_build_object('ok', true, 'permissions', COALESCE((
    SELECT jsonb_agg(jsonb_build_object(
      'department', department, 'read', can_read, 'create', can_create,
      'update', can_update, 'delete', can_delete, 'expires_at', expires_at
    ) ORDER BY department)
    FROM public.mcc_admin_permissions WHERE admin_id = p_admin_id
  ), '[]'::jsonb));
END;
$$;

CREATE OR REPLACE FUNCTION public.mcc_manage_admin_permissions_unchecked(
  p_token text, p_admin_id uuid, p_permissions jsonb DEFAULT '[]'::jsonb
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record;
  v_permission jsonb;
  v_department text;
  v_expires_at timestamptz;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND OR v_admin.admin_role <> 0 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Only a Super Admin can assign department access');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.profiles WHERE id = p_admin_id AND admin_role IS NOT NULL) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Admin profile not found');
  END IF;

  FOR v_permission IN SELECT * FROM jsonb_array_elements(COALESCE(p_permissions, '[]'::jsonb)) LOOP
    v_department := v_permission->>'department';
    v_expires_at := NULLIF(v_permission->>'expires_at', '')::timestamptz;
    IF v_expires_at IS NOT NULL AND v_expires_at <= now() THEN
      RETURN jsonb_build_object('ok', false, 'error', 'Each access expiry must be in the future');
    END IF;
    IF v_department NOT IN (
      'executive', 'marketplace', 'people', 'customer_success', 'growth',
      'intelligence', 'knowledge', 'decisions', 'roadmap', 'trust_safety',
      'finance', 'ai', 'whatsapp_operations', 'release_management', 'audit'
    ) AND COALESCE((v_permission->>'read')::boolean, false) THEN
      RETURN jsonb_build_object('ok', false, 'error', 'Unknown department in access set');
    END IF;
  END LOOP;

  DELETE FROM public.mcc_admin_permissions WHERE admin_id = p_admin_id;
  FOR v_permission IN SELECT * FROM jsonb_array_elements(COALESCE(p_permissions, '[]'::jsonb)) LOOP
    v_department := v_permission->>'department';
    v_expires_at := NULLIF(v_permission->>'expires_at', '')::timestamptz;
    IF v_department IN (
      'executive', 'marketplace', 'people', 'customer_success', 'growth',
      'intelligence', 'knowledge', 'decisions', 'roadmap', 'trust_safety',
      'finance', 'ai', 'whatsapp_operations', 'release_management', 'audit'
    ) AND COALESCE((v_permission->>'read')::boolean, false) THEN
      INSERT INTO public.mcc_admin_permissions
        (admin_id, department, can_read, can_create, can_update, can_delete, expires_at, created_by, updated_by)
      VALUES
        (p_admin_id, v_department, true,
         COALESCE((v_permission->>'create')::boolean, false),
         COALESCE((v_permission->>'update')::boolean, false),
         COALESCE((v_permission->>'delete')::boolean, false),
         v_expires_at, v_admin.admin_id, v_admin.admin_id);
    END IF;
  END LOOP;
  INSERT INTO public.audit_log (admin_id, admin_name, action, target_type, target_id, details)
  VALUES (v_admin.admin_id, v_admin.admin_name, 'mcc_assign_permissions', 'profile', p_admin_id::text,
          jsonb_build_object('permissions', p_permissions));
  RETURN jsonb_build_object('ok', true);
END;
$$;

CREATE OR REPLACE FUNCTION public.mcc_universal_search(p_token text, p_query text, p_limit integer DEFAULT 12)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_admin record; v_rows jsonb;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF v_admin.admin_id IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'Unauthorized'); END IF;
  IF length(btrim(p_query)) < 2 THEN RETURN jsonb_build_object('ok', true, 'rows', '[]'::jsonb); END IF;
  SELECT COALESCE(jsonb_agg(row_to_json(s)), '[]'::jsonb) INTO v_rows FROM (
    SELECT id, 'record'::text AS kind, department, module, title, summary, updated_at
    FROM public.mcc_work_items
    WHERE (title ILIKE '%' || p_query || '%' OR COALESCE(summary, '') ILIKE '%' || p_query || '%')
      AND public.mcc_can_access(p_token, department, 'read')
    UNION ALL
    SELECT id, 'decision'::text, 'decisions', 'Decision Journal', decision, problem, updated_at
    FROM public.mcc_decisions
    WHERE (decision ILIKE '%' || p_query || '%' OR problem ILIKE '%' || p_query || '%')
      AND public.mcc_can_access(p_token, 'decisions', 'read')
    ORDER BY updated_at DESC LIMIT GREATEST(1, LEAST(p_limit, 30))
  ) s;
  RETURN jsonb_build_object('ok', true, 'rows', v_rows);
END;
$$;

-- Reviewer selectors and assignment validation must ignore expired reviewer grants.
CREATE OR REPLACE FUNCTION public.admin_moderation_list(
  p_token text,
  p_status text DEFAULT 'pending',
  p_page integer DEFAULT 0,
  p_assigned_admin_id uuid DEFAULT NULL,
  p_unassigned boolean DEFAULT false
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_total integer; v_flags jsonb; v_assignees jsonb;
BEGIN
  IF NOT public.mcc_can_access(p_token, 'trust_safety', 'read') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Trust and safety access required');
  END IF;
  IF COALESCE(p_status, 'pending') NOT IN ('all', 'pending', 'approved', 'removed') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Invalid flag status filter');
  END IF;

  SELECT count(*) INTO v_total FROM public.flags f
  WHERE (COALESCE(p_status, 'pending') = 'all' OR f.status = p_status)
    AND (p_assigned_admin_id IS NULL OR f.assigned_to = p_assigned_admin_id)
    AND (NOT COALESCE(p_unassigned, false) OR f.assigned_to IS NULL);
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'id', q.id, 'reason', q.reason, 'status', q.status, 'assigned_to', q.assigned_to,
      'created_at', q.created_at, 'product_title', q.product_title, 'product_price', q.product_price,
      'product_id', q.product_id, 'reporter_name', q.reporter_name, 'assignee_name', q.assignee_name
    ) ORDER BY q.created_at_sort DESC), '[]'::jsonb)
    INTO v_flags
  FROM (
    SELECT f.id, f.reason, f.status, f.assigned_to,
      to_char(f.created_at, 'DD Mon YYYY HH24:MI') AS created_at, f.created_at AS created_at_sort,
      p.title AS product_title, p.price AS product_price, p.id AS product_id,
      COALESCE(r.full_name, r.email, 'Account unavailable') AS reporter_name,
      COALESCE(a.full_name, a.email) AS assignee_name
    FROM public.flags f
    LEFT JOIN public.products p ON p.id = f.product_id
    LEFT JOIN public.profiles r ON r.id = f.reporter_id
    LEFT JOIN public.profiles a ON a.id = f.assigned_to
    WHERE (COALESCE(p_status, 'pending') = 'all' OR f.status = p_status)
      AND (p_assigned_admin_id IS NULL OR f.assigned_to = p_assigned_admin_id)
      AND (NOT COALESCE(p_unassigned, false) OR f.assigned_to IS NULL)
    ORDER BY f.created_at DESC LIMIT 25 OFFSET GREATEST(COALESCE(p_page, 0), 0) * 25
  ) q;
  SELECT COALESCE(jsonb_agg(jsonb_build_object('id', pr.id, 'name', COALESCE(pr.full_name, pr.email)) ORDER BY pr.full_name, pr.email), '[]'::jsonb)
    INTO v_assignees
  FROM public.profiles pr
  WHERE pr.admin_role IS NOT NULL AND NOT COALESCE(pr.is_banned, false)
    AND (pr.admin_role = 0 OR EXISTS (
      SELECT 1 FROM public.mcc_admin_permissions mp
      WHERE mp.admin_id = pr.id AND mp.department = 'trust_safety'
        AND mp.can_read AND mp.can_update AND (mp.expires_at IS NULL OR mp.expires_at > now())
    ));
  RETURN jsonb_build_object('ok', true, 'flags', v_flags, 'total', v_total, 'assignees', v_assignees);
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_assign_flag(
  p_token text, p_flag_id uuid, p_assigned_admin_id uuid DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_admin record; v_old_assignee uuid; v_assignee_name text;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND OR NOT public.mcc_can_access(p_token, 'trust_safety', 'update') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Trust and safety update access required');
  END IF;
  IF p_assigned_admin_id IS NOT NULL THEN
    SELECT COALESCE(pr.full_name, pr.email) INTO v_assignee_name
    FROM public.profiles pr
    WHERE pr.id = p_assigned_admin_id AND pr.admin_role IS NOT NULL AND NOT COALESCE(pr.is_banned, false)
      AND (pr.admin_role = 0 OR EXISTS (
        SELECT 1 FROM public.mcc_admin_permissions mp
        WHERE mp.admin_id = pr.id AND mp.department = 'trust_safety'
          AND mp.can_read AND mp.can_update AND (mp.expires_at IS NULL OR mp.expires_at > now())
      ));
    IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'Reviewer admin not found or inactive'); END IF;
  END IF;
  SELECT assigned_to INTO v_old_assignee FROM public.flags
    WHERE id = p_flag_id AND status = 'pending' FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'Flag is no longer pending review'); END IF;
  IF v_old_assignee IS NOT DISTINCT FROM p_assigned_admin_id THEN RETURN jsonb_build_object('ok', true, 'changed', false); END IF;
  UPDATE public.flags SET assigned_to = p_assigned_admin_id WHERE id = p_flag_id;
  INSERT INTO public.audit_log (admin_id, admin_name, action, target_type, target_id, details)
  VALUES (v_admin.admin_id, v_admin.admin_name, 'flag_assignment_changed', 'flag', p_flag_id::text,
    jsonb_build_object('previous_assignee_id', v_old_assignee, 'assigned_admin_id', p_assigned_admin_id,
                       'assigned_admin_name', v_assignee_name));
  RETURN jsonb_build_object('ok', true);
END;
$$;

REVOKE ALL ON FUNCTION public.mcc_manage_admin_permissions_unchecked(text, uuid, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mcc_can_access(text, text, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mcc_universal_search(text, text, integer) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_moderation_list(text, text, integer, uuid, boolean) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_assign_flag(text, uuid, uuid) TO anon, authenticated;
