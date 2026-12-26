-- Flag decisions must include a staff rationale, which is stored in the audit log.
CREATE OR REPLACE FUNCTION public.admin_action(
  p_token text,
  p_action text,
  p_target_type text DEFAULT NULL,
  p_target_id text DEFAULT NULL,
  p_details jsonb DEFAULT '{}'::jsonb
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_department text;
  v_details jsonb := COALESCE(p_details, '{}'::jsonb);
  v_reason text;
  v_resolution text;
  v_admin record;
  v_product_id uuid;
  v_flag_status text;
BEGIN
  v_department := CASE p_action
    WHEN 'ban_user' THEN 'people' WHEN 'unban_user' THEN 'people'
    WHEN 'remove_listing' THEN 'marketplace' WHEN 'restore_listing' THEN 'marketplace'
    WHEN 'resolve_flag' THEN 'trust_safety' ELSE NULL END;
  IF v_department IS NULL OR NOT public.mcc_can_access(p_token, v_department, 'update') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'You do not have permission for this action');
  END IF;

  IF p_action = 'resolve_flag' THEN
    v_reason := trim(COALESCE(v_details->>'reason', ''));
    v_resolution := v_details->>'resolution';
    IF p_target_type IS DISTINCT FROM 'flag' OR v_resolution NOT IN ('approved', 'removed') THEN
      RETURN jsonb_build_object('ok', false, 'error', 'Invalid flag review request');
    END IF;
    IF length(v_reason) < 8 THEN
      RETURN jsonb_build_object('ok', false, 'error', 'Enter a moderation reason of at least 8 characters');
    END IF;
    v_details := v_details || jsonb_build_object('reason', v_reason);

    BEGIN
      SELECT * INTO v_admin FROM public._admin_check_token(p_token);
      IF NOT FOUND THEN
        RETURN jsonb_build_object('ok', false, 'error', 'Invalid or expired session');
      END IF;
      SELECT product_id, status INTO v_product_id, v_flag_status
      FROM public.flags WHERE id = p_target_id::uuid FOR UPDATE;
    EXCEPTION WHEN invalid_text_representation THEN
      RETURN jsonb_build_object('ok', false, 'error', 'Flag was not found');
    END;
    IF v_flag_status IS DISTINCT FROM 'pending' THEN
      RETURN jsonb_build_object('ok', false, 'error', 'Flag is no longer pending review');
    END IF;
    UPDATE public.flags
      SET status = v_resolution, resolved_by = v_admin.admin_id, resolved_at = now()
      WHERE id = p_target_id::uuid;
    IF v_resolution = 'removed' THEN
      UPDATE public.products SET is_active = false WHERE id = v_product_id;
    END IF;
    INSERT INTO public.audit_log (admin_id, admin_name, action, target_type, target_id, details)
      VALUES (v_admin.admin_id, v_admin.admin_name, 'resolve_flag', 'flag', p_target_id, v_details);
    RETURN jsonb_build_object('ok', true);
  END IF;

  RETURN public.admin_action_unchecked(p_token, p_action, p_target_type, p_target_id, v_details);
END;
$$;

REVOKE ALL ON FUNCTION public.admin_action(text, text, text, text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_action(text, text, text, text, jsonb) TO anon, authenticated;
