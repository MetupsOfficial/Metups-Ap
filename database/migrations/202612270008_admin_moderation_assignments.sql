-- Add reviewer ownership and queue filters for unresolved moderation flags.
ALTER TABLE public.flags
  ADD COLUMN IF NOT EXISTS assigned_to uuid REFERENCES public.profiles(id) ON DELETE SET NULL;
CREATE INDEX IF NOT EXISTS flags_assigned_status_created_idx
  ON public.flags (assigned_to, status, created_at DESC);

CREATE OR REPLACE FUNCTION public.admin_moderation_list(
  p_token text,
  p_status text DEFAULT 'pending',
  p_page integer DEFAULT 0,
  p_assigned_admin_id uuid DEFAULT NULL,
  p_unassigned boolean DEFAULT false
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_total integer;
  v_flags jsonb;
  v_assignees jsonb;
BEGIN
  IF NOT public.mcc_can_access(p_token, 'trust_safety', 'read') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Trust and safety access required');
  END IF;
  IF COALESCE(p_status, 'pending') NOT IN ('all', 'pending', 'approved', 'removed') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Invalid flag status filter');
  END IF;

  SELECT count(*) INTO v_total
  FROM public.flags f
  WHERE (COALESCE(p_status, 'pending') = 'all' OR f.status = p_status)
    AND (p_assigned_admin_id IS NULL OR f.assigned_to = p_assigned_admin_id)
    AND (NOT COALESCE(p_unassigned, false) OR f.assigned_to IS NULL);

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'id', q.id,
      'reason', q.reason,
      'status', q.status,
      'assigned_to', q.assigned_to,
      'created_at', q.created_at,
      'product_title', q.product_title,
      'product_price', q.product_price,
      'product_id', q.product_id,
      'reporter_name', q.reporter_name,
      'assignee_name', q.assignee_name
    ) ORDER BY q.created_at_sort DESC), '[]'::jsonb)
    INTO v_flags
  FROM (
    SELECT f.id, f.reason, f.status, f.assigned_to,
      to_char(f.created_at, 'DD Mon YYYY HH24:MI') AS created_at,
      f.created_at AS created_at_sort,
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
    ORDER BY f.created_at DESC
    LIMIT 25 OFFSET GREATEST(COALESCE(p_page, 0), 0) * 25
  ) q;

  SELECT COALESCE(jsonb_agg(jsonb_build_object('id', id, 'name', COALESCE(full_name, email)) ORDER BY full_name, email), '[]'::jsonb)
    INTO v_assignees
  FROM public.profiles
  WHERE admin_role IS NOT NULL AND NOT COALESCE(is_banned, false)
    AND (admin_role = 0 OR EXISTS (
      SELECT 1 FROM public.mcc_admin_permissions mp
      WHERE mp.admin_id = profiles.id AND mp.department = 'trust_safety'
        AND mp.can_read AND mp.can_update
    ));

  RETURN jsonb_build_object('ok', true, 'flags', v_flags, 'total', v_total,
                            'assignees', v_assignees);
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_assign_flag(
  p_token text, p_flag_id uuid, p_assigned_admin_id uuid DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record;
  v_old_assignee uuid;
  v_assignee_name text;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND OR NOT public.mcc_can_access(p_token, 'trust_safety', 'update') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Trust and safety update access required');
  END IF;
  IF p_assigned_admin_id IS NOT NULL THEN
    SELECT COALESCE(full_name, email) INTO v_assignee_name
    FROM public.profiles WHERE id = p_assigned_admin_id AND admin_role IS NOT NULL
      AND NOT COALESCE(is_banned, false)
      AND (admin_role = 0 OR EXISTS (
        SELECT 1 FROM public.mcc_admin_permissions mp
        WHERE mp.admin_id = profiles.id AND mp.department = 'trust_safety'
          AND mp.can_read AND mp.can_update
      ));
    IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'Reviewer admin not found or inactive'); END IF;
  END IF;

  SELECT assigned_to INTO v_old_assignee FROM public.flags
    WHERE id = p_flag_id AND status = 'pending' FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'Flag is no longer pending review'); END IF;
  IF v_old_assignee IS NOT DISTINCT FROM p_assigned_admin_id THEN
    RETURN jsonb_build_object('ok', true, 'changed', false);
  END IF;
  UPDATE public.flags SET assigned_to = p_assigned_admin_id WHERE id = p_flag_id;
  INSERT INTO public.audit_log (admin_id, admin_name, action, target_type, target_id, details)
  VALUES (v_admin.admin_id, v_admin.admin_name, 'flag_assignment_changed', 'flag', p_flag_id::text,
    jsonb_build_object('previous_assignee_id', v_old_assignee,
                       'assigned_admin_id', p_assigned_admin_id,
                       'assigned_admin_name', v_assignee_name));
  RETURN jsonb_build_object('ok', true);
END;
$$;

REVOKE ALL ON FUNCTION public.admin_moderation_list(text, text, integer, uuid, boolean) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_assign_flag(text, uuid, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_moderation_list(text, text, integer, uuid, boolean) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_assign_flag(text, uuid, uuid) TO anon, authenticated;
