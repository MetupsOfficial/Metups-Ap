-- Record a required rationale for Super Admin changes to organization access.
ALTER FUNCTION public.mcc_manage_admin_permissions(text, uuid, jsonb)
  RENAME TO mcc_manage_admin_permissions_unchecked;
REVOKE ALL ON FUNCTION public.mcc_manage_admin_permissions_unchecked(text, uuid, jsonb)
  FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.mcc_manage_admin_permissions(
  p_token text, p_admin_id uuid, p_permissions jsonb DEFAULT '[]'::jsonb
) RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  SELECT jsonb_build_object('ok', false,
    'error', 'An access change reason is required. Use the updated access form.')
$$;

CREATE OR REPLACE FUNCTION public.mcc_save_admin_permissions(
  p_token text, p_admin_id uuid, p_permissions jsonb, p_reason text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record;
  v_result jsonb;
  v_reason text := trim(COALESCE(p_reason, ''));
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND OR v_admin.admin_role <> 0 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Only a Super Admin can assign department access');
  END IF;
  IF length(v_reason) < 8 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Enter an access change reason of at least 8 characters');
  END IF;
  v_result := public.mcc_manage_admin_permissions_unchecked(p_token, p_admin_id, p_permissions);
  IF COALESCE((v_result->>'ok')::boolean, false) THEN
    INSERT INTO public.audit_log (admin_id, admin_name, action, target_type, target_id, details)
    VALUES (v_admin.admin_id, v_admin.admin_name, 'admin_access_reason', 'profile', p_admin_id::text,
      jsonb_build_object('operation', 'department_permissions', 'reason', v_reason));
  END IF;
  RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_manage_admins(
  p_token text, p_action text, p_target jsonb DEFAULT '{}'::jsonb
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record;
  v_result jsonb;
  v_profile_id uuid;
  v_role integer;
  v_reason text := trim(COALESCE(p_target->>'reason', ''));
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'Unauthorized'); END IF;
  IF p_action = 'list' AND v_admin.admin_role <> 0 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Only a Super Admin can view administrator accounts');
  END IF;
  IF p_action IN ('create', 'update_role', 'deactivate') AND length(v_reason) < 8 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Enter an access change reason of at least 8 characters');
  END IF;

  v_result := public.admin_manage_admins_unchecked(p_token, p_action, p_target);
  IF COALESCE((v_result->>'ok')::boolean, false) THEN
    IF p_action = 'create' THEN
      v_role := COALESCE(NULLIF(p_target->>'role', '')::integer, 1);
      SELECT id INTO v_profile_id FROM public.profiles
      WHERE lower(trim(email)) = lower(trim(p_target->>'email')) AND admin_role = v_role;
      IF v_profile_id IS NOT NULL THEN PERFORM public.mcc_apply_admin_role_preset(v_profile_id, v_role); END IF;
    ELSIF p_action = 'update_role' THEN
      v_profile_id := NULLIF(p_target->>'id', '')::uuid;
      v_role := NULLIF(p_target->>'role', '')::integer;
      IF v_profile_id IS NOT NULL AND v_role IS NOT NULL THEN
        PERFORM public.mcc_apply_admin_role_preset(v_profile_id, v_role);
      END IF;
    ELSIF p_action = 'deactivate' THEN
      v_profile_id := NULLIF(p_target->>'id', '')::uuid;
      DELETE FROM public.mcc_admin_permissions WHERE admin_id = v_profile_id;
    END IF;

    IF p_action IN ('create', 'update_role', 'deactivate') THEN
      INSERT INTO public.audit_log (admin_id, admin_name, action, target_type, target_id, details)
      VALUES (v_admin.admin_id, v_admin.admin_name, 'admin_access_reason', 'profile',
        COALESCE(v_profile_id::text, p_target->>'id'),
        jsonb_build_object('operation', p_action, 'role', p_target->>'role', 'reason', v_reason));
    END IF;
  END IF;
  RETURN v_result;
END;
$$;

REVOKE ALL ON FUNCTION public.mcc_manage_admin_permissions(text, uuid, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mcc_save_admin_permissions(text, uuid, jsonb, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_manage_admins(text, text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mcc_manage_admin_permissions(text, uuid, jsonb) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mcc_save_admin_permissions(text, uuid, jsonb, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_manage_admins(text, text, jsonb) TO anon, authenticated;
