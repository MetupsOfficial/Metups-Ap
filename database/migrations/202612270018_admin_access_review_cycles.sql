-- Snapshot current department grants into dated review campaigns and track completion.
CREATE TABLE IF NOT EXISTS public.mcc_admin_access_review_cycles (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  title text NOT NULL,
  due_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  created_by uuid,
  created_by_name text NOT NULL,
  closed_at timestamptz,
  closed_by uuid,
  closed_by_name text
);
CREATE UNIQUE INDEX IF NOT EXISTS mcc_admin_access_review_one_open_cycle_idx
  ON public.mcc_admin_access_review_cycles ((true)) WHERE closed_at IS NULL;
CREATE TABLE IF NOT EXISTS public.mcc_admin_access_review_cycle_items (
  cycle_id uuid NOT NULL REFERENCES public.mcc_admin_access_review_cycles(id) ON DELETE CASCADE,
  target_admin_id uuid NOT NULL,
  target_admin_name text NOT NULL,
  email text,
  department text NOT NULL,
  permission_snapshot jsonb NOT NULL,
  reviewed_at timestamptz,
  decision text CHECK (decision IN ('retain', 'revoke')),
  reason text,
  reviewer_id uuid,
  reviewer_name text,
  PRIMARY KEY (cycle_id, target_admin_id, department)
);
ALTER TABLE public.mcc_admin_access_review_cycles ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.mcc_admin_access_review_cycle_items ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.mcc_admin_access_review_cycles, public.mcc_admin_access_review_cycle_items
  FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.mcc_start_admin_access_review_cycle(
  p_token text, p_title text, p_due_at timestamptz
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record;
  v_title text := btrim(COALESCE(p_title, ''));
  v_cycle_id uuid;
  v_items integer;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND OR v_admin.admin_role <> 0 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Only a Super Admin can start an access review cycle');
  END IF;
  IF length(v_title) < 4 OR length(v_title) > 120 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Enter a cycle title between 4 and 120 characters');
  END IF;
  IF p_due_at IS NULL OR p_due_at <= now() THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Choose a due date in the future');
  END IF;
  IF EXISTS (SELECT 1 FROM public.mcc_admin_access_review_cycles WHERE closed_at IS NULL) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Close the current access review cycle before starting another');
  END IF;

  INSERT INTO public.mcc_admin_access_review_cycles (title, due_at, created_by, created_by_name)
  VALUES (v_title, p_due_at, v_admin.admin_id, v_admin.admin_name)
  RETURNING id INTO v_cycle_id;
  INSERT INTO public.mcc_admin_access_review_cycle_items
    (cycle_id, target_admin_id, target_admin_name, email, department, permission_snapshot)
  SELECT v_cycle_id, p.id, COALESCE(p.full_name, p.email, 'Administrator'), p.email, mp.department,
    jsonb_build_object('read', mp.can_read, 'create', mp.can_create, 'update', mp.can_update,
                       'delete', mp.can_delete, 'expires_at', mp.expires_at)
  FROM public.mcc_admin_permissions mp
  JOIN public.profiles p ON p.id = mp.admin_id
  WHERE p.admin_role BETWEEN 1 AND 3 AND NOT COALESCE(p.is_banned, false);
  GET DIAGNOSTICS v_items = ROW_COUNT;
  IF v_items = 0 THEN
    DELETE FROM public.mcc_admin_access_review_cycles WHERE id = v_cycle_id;
    RETURN jsonb_build_object('ok', false, 'error', 'There are no active department grants to review');
  END IF;

  INSERT INTO public.audit_log (admin_id, admin_name, action, target_type, target_id, details)
  VALUES (v_admin.admin_id, v_admin.admin_name, 'admin_access_review_cycle_started', 'access_review_cycle',
          v_cycle_id::text, jsonb_build_object('title', v_title, 'due_at', p_due_at, 'items', v_items));
  RETURN jsonb_build_object('ok', true, 'cycle_id', v_cycle_id, 'items', v_items);
END;
$$;

CREATE OR REPLACE FUNCTION public.mcc_review_admin_access_cycle(
  p_token text, p_cycle_id uuid, p_admin_id uuid, p_department text,
  p_decision text, p_reason text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record;
  v_item public.mcc_admin_access_review_cycle_items%ROWTYPE;
  v_current_snapshot jsonb;
  v_result jsonb;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND OR v_admin.admin_role <> 0 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Only a Super Admin can review department access');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.mcc_admin_access_review_cycles
                 WHERE id = p_cycle_id AND closed_at IS NULL) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'This access review cycle is closed or unavailable');
  END IF;
  SELECT * INTO v_item
  FROM public.mcc_admin_access_review_cycle_items
  WHERE cycle_id = p_cycle_id AND target_admin_id = p_admin_id AND department = p_department
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'This grant was not included in the selected cycle');
  END IF;
  IF v_item.reviewed_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'This grant has already been reviewed in this cycle');
  END IF;
  SELECT jsonb_build_object('read', can_read, 'create', can_create, 'update', can_update,
                            'delete', can_delete, 'expires_at', expires_at)
  INTO v_current_snapshot
  FROM public.mcc_admin_permissions
  WHERE admin_id = p_admin_id AND department = p_department;
  IF NOT FOUND OR v_current_snapshot IS DISTINCT FROM v_item.permission_snapshot THEN
    RETURN jsonb_build_object('ok', false,
      'error', 'This grant changed after the cycle started. Review it outside the cycle or start a new cycle.');
  END IF;

  v_result := public.mcc_review_admin_access(p_token, p_admin_id, p_department, p_decision, p_reason);
  IF NOT COALESCE((v_result->>'ok')::boolean, false) THEN RETURN v_result; END IF;
  UPDATE public.mcc_admin_access_review_cycle_items
  SET reviewed_at = now(), decision = p_decision, reason = btrim(p_reason),
      reviewer_id = v_admin.admin_id, reviewer_name = v_admin.admin_name
  WHERE cycle_id = p_cycle_id AND target_admin_id = p_admin_id AND department = p_department;
  RETURN jsonb_build_object('ok', true, 'decision', p_decision);
END;
$$;

CREATE OR REPLACE FUNCTION public.mcc_close_admin_access_review_cycle(p_token text, p_cycle_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record;
  v_pending integer;
  v_title text;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND OR v_admin.admin_role <> 0 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Only a Super Admin can close an access review cycle');
  END IF;
  SELECT c.title, count(*) FILTER (WHERE i.reviewed_at IS NULL)::integer
  INTO v_title, v_pending
  FROM public.mcc_admin_access_review_cycles c
  JOIN public.mcc_admin_access_review_cycle_items i ON i.cycle_id = c.id
  WHERE c.id = p_cycle_id AND c.closed_at IS NULL
  GROUP BY c.title;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Open access review cycle not found');
  END IF;
  UPDATE public.mcc_admin_access_review_cycles
  SET closed_at = now(), closed_by = v_admin.admin_id, closed_by_name = v_admin.admin_name
  WHERE id = p_cycle_id AND closed_at IS NULL;
  INSERT INTO public.audit_log (admin_id, admin_name, action, target_type, target_id, details)
  VALUES (v_admin.admin_id, v_admin.admin_name, 'admin_access_review_cycle_closed', 'access_review_cycle',
          p_cycle_id::text, jsonb_build_object('title', v_title, 'pending_items', v_pending));
  RETURN jsonb_build_object('ok', true, 'pending_items', v_pending);
END;
$$;

CREATE OR REPLACE FUNCTION public.mcc_list_admin_access_review_cycles(p_token text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record;
  v_cycles jsonb;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND OR v_admin.admin_role <> 0 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Only a Super Admin can view access review cycles');
  END IF;
  SELECT COALESCE(jsonb_agg(row_to_json(cycle_row) ORDER BY cycle_row.created_at DESC), '[]'::jsonb)
  INTO v_cycles
  FROM (
    SELECT c.id, c.title, c.due_at, c.created_at, c.created_by_name, c.closed_at, c.closed_by_name,
      count(i.cycle_id)::integer AS total_items,
      count(i.cycle_id) FILTER (WHERE i.reviewed_at IS NOT NULL)::integer AS completed_items,
      count(i.cycle_id) FILTER (WHERE i.reviewed_at IS NULL)::integer AS pending_items,
      c.closed_at IS NULL AS is_open,
      c.closed_at IS NULL AND c.due_at < now() AS is_overdue
    FROM public.mcc_admin_access_review_cycles c
    LEFT JOIN public.mcc_admin_access_review_cycle_items i ON i.cycle_id = c.id
    GROUP BY c.id
    ORDER BY c.created_at DESC
    LIMIT 20
  ) cycle_row;
  RETURN jsonb_build_object('ok', true, 'cycles', v_cycles);
END;
$$;

REVOKE ALL ON FUNCTION public.mcc_start_admin_access_review_cycle(text, text, timestamptz) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mcc_review_admin_access_cycle(text, uuid, uuid, text, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mcc_close_admin_access_review_cycle(text, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mcc_list_admin_access_review_cycles(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mcc_start_admin_access_review_cycle(text, text, timestamptz) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mcc_review_admin_access_cycle(text, uuid, uuid, text, text, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mcc_close_admin_access_review_cycle(text, uuid) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mcc_list_admin_access_review_cycles(text) TO anon, authenticated;
