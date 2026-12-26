-- Allow a Super Admin to restore a deactivated admin with a fresh role preset.
CREATE OR REPLACE FUNCTION public.mcc_reactivate_admin(
  p_token text,
  p_admin_id uuid,
  p_reason text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_actor record;
  v_target public.admin_users%ROWTYPE;
  v_reason text := btrim(COALESCE(p_reason, ''));
BEGIN
  SELECT * INTO v_actor FROM public._admin_check_token(p_token);
  IF NOT FOUND OR v_actor.admin_role <> 0 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Only a Super Admin can reactivate administrator accounts');
  END IF;
  IF length(v_reason) < 8 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Enter an access change reason of at least 8 characters');
  END IF;

  SELECT * INTO v_target
  FROM public.admin_users
  WHERE id = p_admin_id AND role > 0
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Administrator account not found');
  END IF;
  IF v_target.is_active THEN
    RETURN jsonb_build_object('ok', false, 'error', 'This administrator account is already active');
  END IF;
  IF v_target.profile_id IS NULL OR v_target.role NOT IN (1, 2, 3) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'This account is missing a linked Metups profile or valid role');
  END IF;

  UPDATE public.admin_users SET is_active = true WHERE id = v_target.id;
  IF v_target.profile_id IS NOT NULL THEN
    UPDATE public.profiles SET is_admin = true WHERE id = v_target.profile_id;
  END IF;
  PERFORM public.mcc_apply_admin_role_preset(v_target.id, v_target.role::integer);

  INSERT INTO public.audit_log (admin_id, admin_name, action, target_type, target_id, details)
  VALUES (v_actor.admin_id, v_actor.admin_name, 'admin_access_reason', 'profile', v_target.id::text,
    jsonb_build_object('operation', 'reactivate', 'role', v_target.role, 'reason', v_reason,
                       'access_preset_restored', true));
  RETURN jsonb_build_object('ok', true, 'role', v_target.role);
END;
$$;

REVOKE ALL ON FUNCTION public.mcc_reactivate_admin(text, uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mcc_reactivate_admin(text, uuid, text) TO anon, authenticated;
