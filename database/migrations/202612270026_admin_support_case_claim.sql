-- Let support staff claim an unassigned case atomically from the shared queue.
CREATE OR REPLACE FUNCTION public.admin_support_claim_case(p_token text, p_case_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record;
  v_case public.admin_support_cases%ROWTYPE;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND OR NOT public.mcc_can_access(p_token, 'customer_success', 'update') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Customer success update access required');
  END IF;

  SELECT * INTO v_case
  FROM public.admin_support_cases
  WHERE id = p_case_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Case not found');
  END IF;
  IF v_case.status IN ('resolved', 'closed') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Resolved or closed cases cannot be claimed');
  END IF;
  IF v_case.assigned_to IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'This case has already been claimed');
  END IF;

  UPDATE public.admin_support_cases
  SET assigned_to = v_admin.admin_id, updated_by = v_admin.admin_id, updated_at = now()
  WHERE id = p_case_id;
  INSERT INTO public.admin_support_case_events (case_id, actor_id, event_type, body, metadata)
  VALUES (p_case_id, v_admin.admin_id, 'assignment_changed',
    'Case claimed by ' || v_admin.admin_name,
    jsonb_build_object('from', NULL, 'to', v_admin.admin_id, 'reason', 'claimed_from_queue'));
  INSERT INTO public.audit_log (admin_id, admin_name, action, target_type, target_id, details)
  VALUES (v_admin.admin_id, v_admin.admin_name, 'support_case_claimed', 'support_case', p_case_id::text,
    jsonb_build_object('case_id', p_case_id));
  RETURN jsonb_build_object('ok', true, 'case_id', p_case_id, 'assigned_to', v_admin.admin_id);
END;
$$;

REVOKE ALL ON FUNCTION public.admin_support_claim_case(text, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_support_claim_case(text, uuid) TO anon, authenticated;
