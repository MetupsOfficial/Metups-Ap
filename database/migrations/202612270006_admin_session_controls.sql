-- Let Super Admins inspect active administrator sessions and revoke access.
CREATE OR REPLACE FUNCTION public.mcc_manage_admin_sessions(
  p_token text,
  p_action text,
  p_admin_id uuid,
  p_session_id uuid DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record;
  v_sessions jsonb;
  v_revoked integer := 0;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND OR v_admin.admin_role <> 0 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Only a Super Admin can manage administrator sessions');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.profiles WHERE id = p_admin_id AND admin_role IS NOT NULL) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Administrator profile not found');
  END IF;

  IF p_action = 'list' THEN
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'id', s.id,
      'created_at', s.created_at,
      'expires_at', s.expires_at,
      'ip_address', s.ip_address
    ) ORDER BY s.created_at DESC), '[]'::jsonb)
    INTO v_sessions
    FROM public.admin_sessions s
    WHERE COALESCE(s.profile_id, s.admin_id) = p_admin_id
      AND s.expires_at > now();
    RETURN jsonb_build_object('ok', true, 'sessions', v_sessions);
  ELSIF p_action = 'revoke' THEN
    IF p_session_id IS NULL THEN
      RETURN jsonb_build_object('ok', false, 'error', 'Choose a session to revoke');
    END IF;
    DELETE FROM public.admin_sessions s
      WHERE s.id = p_session_id
        AND COALESCE(s.profile_id, s.admin_id) = p_admin_id
        AND s.expires_at > now();
    GET DIAGNOSTICS v_revoked = ROW_COUNT;
  ELSIF p_action = 'revoke_all' THEN
    DELETE FROM public.admin_sessions s
      WHERE COALESCE(s.profile_id, s.admin_id) = p_admin_id
        AND s.expires_at > now();
    GET DIAGNOSTICS v_revoked = ROW_COUNT;
  ELSE
    RETURN jsonb_build_object('ok', false, 'error', 'Unknown session action');
  END IF;

  IF v_revoked > 0 THEN
    INSERT INTO public.audit_log (admin_id, admin_name, action, target_type, target_id, details)
    VALUES (v_admin.admin_id, v_admin.admin_name, 'admin_sessions_revoked', 'profile', p_admin_id::text,
      jsonb_build_object('session_id', p_session_id, 'revoked_count', v_revoked));
  END IF;
  RETURN jsonb_build_object('ok', true, 'revoked_count', v_revoked);
END;
$$;

REVOKE ALL ON FUNCTION public.mcc_manage_admin_sessions(text, text, uuid, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mcc_manage_admin_sessions(text, text, uuid, uuid) TO anon, authenticated;
