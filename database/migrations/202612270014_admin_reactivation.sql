-- Keep inactive administrator identities available for controlled reactivation.
CREATE TABLE IF NOT EXISTS public.mcc_admin_deactivated_accounts (
  profile_id uuid PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
  role smallint NOT NULL CHECK (role BETWEEN 1 AND 3),
  deactivated_at timestamptz NOT NULL DEFAULT now(),
  deactivated_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  reason text NOT NULL
);
ALTER TABLE public.mcc_admin_deactivated_accounts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.mcc_admin_deactivated_accounts FROM PUBLIC, anon, authenticated;

-- Recover previous role values for accounts removed before this migration.
WITH removals AS (
  SELECT DISTINCT ON (al.target_id)
    al.target_id::uuid AS profile_id, al.admin_id, al.created_at
  FROM public.audit_log al
  WHERE al.action = 'remove_admin_access'
    AND al.target_type = 'profile'
    AND al.target_id ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
  ORDER BY al.target_id, al.created_at DESC
), recoverable AS (
  SELECT p.id AS profile_id, r.admin_id, r.created_at,
    (
      SELECT NULLIF(role_event.details->>'role', '')::smallint
      FROM public.audit_log role_event
      WHERE role_event.target_type = 'profile'
        AND role_event.target_id = p.id::text
        AND role_event.action IN ('grant_admin_access', 'change_admin_role', 'admin_access_reason')
        AND role_event.created_at < r.created_at
        AND NULLIF(role_event.details->>'role', '') ~ '^[1-3]$'
      ORDER BY role_event.created_at DESC
      LIMIT 1
    ) AS previous_role,
    COALESCE((
      SELECT reason_event.details->>'reason'
      FROM public.audit_log reason_event
      WHERE reason_event.action = 'admin_access_reason'
        AND reason_event.target_type = 'profile'
        AND reason_event.target_id = p.id::text
        AND reason_event.details->>'operation' = 'deactivate'
        AND reason_event.created_at >= r.created_at
      ORDER BY reason_event.created_at DESC
      LIMIT 1
    ), 'Recovered from administrator access audit history') AS reason
  FROM removals r
  JOIN public.profiles p ON p.id = r.profile_id
  WHERE p.admin_role IS NULL AND NOT COALESCE(p.is_admin, false)
    AND NOT EXISTS (
      SELECT 1 FROM public.audit_log later_grant
      WHERE later_grant.target_type = 'profile'
        AND later_grant.target_id = p.id::text
        AND later_grant.action IN ('grant_admin_access', 'change_admin_role')
        AND later_grant.created_at > r.created_at
    )
)
INSERT INTO public.mcc_admin_deactivated_accounts (profile_id, role, deactivated_at, deactivated_by, reason)
SELECT profile_id, previous_role, created_at, admin_id, reason
FROM recoverable
WHERE previous_role BETWEEN 1 AND 3
ON CONFLICT (profile_id) DO NOTHING;

CREATE OR REPLACE FUNCTION public.admin_manage_admins(
  p_token text, p_action text, p_target jsonb DEFAULT '{}'::jsonb
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record;
  v_result jsonb;
  v_profile_id uuid;
  v_role integer;
  v_reason text := btrim(COALESCE(p_target->>'reason', ''));
  v_inactive jsonb;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'Unauthorized'); END IF;
  IF p_action = 'list' AND v_admin.admin_role <> 0 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Only a Super Admin can view administrator accounts');
  END IF;
  IF p_action IN ('create', 'update_role', 'deactivate', 'reactivate') AND v_admin.admin_role <> 0 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Only Super Admins can change administrator access');
  END IF;
  IF p_action IN ('create', 'update_role', 'deactivate', 'reactivate') AND length(v_reason) < 8 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Enter an access change reason of at least 8 characters');
  END IF;

  IF p_action = 'reactivate' THEN
    v_profile_id := NULLIF(p_target->>'id', '')::uuid;
    SELECT role INTO v_role
    FROM public.mcc_admin_deactivated_accounts
    WHERE profile_id = v_profile_id
    FOR UPDATE;
    IF NOT FOUND THEN
      RETURN jsonb_build_object('ok', false, 'error', 'No inactive administrator access record was found');
    END IF;
    UPDATE public.profiles
    SET admin_role = v_role, is_admin = true
    WHERE id = v_profile_id AND admin_role IS NULL;
    IF NOT FOUND THEN
      RETURN jsonb_build_object('ok', false, 'error', 'This profile is already an administrator or is unavailable');
    END IF;
    PERFORM public.mcc_apply_admin_role_preset(v_profile_id, v_role::integer);
    DELETE FROM public.mcc_admin_deactivated_accounts WHERE profile_id = v_profile_id;
    v_result := jsonb_build_object('ok', true, 'role', v_role);
  ELSE
    IF p_action = 'deactivate' THEN
      v_profile_id := NULLIF(p_target->>'id', '')::uuid;
      SELECT admin_role INTO v_role FROM public.profiles
      WHERE id = v_profile_id AND admin_role BETWEEN 1 AND 3;
    END IF;
    v_result := public.admin_manage_admins_unchecked(p_token, p_action, p_target);
    IF NOT COALESCE((v_result->>'ok')::boolean, false) THEN RETURN v_result; END IF;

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
      DELETE FROM public.mcc_admin_permissions WHERE admin_id = v_profile_id;
      IF v_profile_id IS NOT NULL AND v_role BETWEEN 1 AND 3 THEN
        INSERT INTO public.mcc_admin_deactivated_accounts
          (profile_id, role, deactivated_by, reason)
        VALUES (v_profile_id, v_role::smallint, v_admin.admin_id, v_reason)
        ON CONFLICT (profile_id) DO UPDATE SET
          role = EXCLUDED.role, deactivated_at = now(),
          deactivated_by = EXCLUDED.deactivated_by, reason = EXCLUDED.reason;
      END IF;
    END IF;
  END IF;

  IF p_action = 'list' THEN
    IF NOT COALESCE((v_result->>'ok')::boolean, false) THEN RETURN v_result; END IF;
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'id', p.id, 'email', p.email, 'name', p.full_name, 'role', d.role,
      'is_active', false,
      'last_login_at', to_char(p.last_seen_at, 'DD Mon YYYY HH24:MI'),
      'created_at', to_char(p.created_at, 'DD Mon YYYY')
    ) ORDER BY d.deactivated_at DESC), '[]'::jsonb)
    INTO v_inactive
    FROM public.mcc_admin_deactivated_accounts d
    JOIN public.profiles p ON p.id = d.profile_id;
    v_result := jsonb_set(v_result, '{admins}', COALESCE(v_result->'admins', '[]'::jsonb) || v_inactive, true);
    RETURN v_result;
  END IF;

  IF p_action IN ('create', 'update_role', 'deactivate', 'reactivate') THEN
    INSERT INTO public.audit_log (admin_id, admin_name, action, target_type, target_id, details)
    VALUES (v_admin.admin_id, v_admin.admin_name, 'admin_access_reason', 'profile', v_profile_id::text,
      jsonb_build_object('operation', p_action, 'role', v_role, 'reason', v_reason,
                         'access_preset_restored', p_action = 'reactivate'));
  END IF;
  RETURN v_result;
END;
$$;

REVOKE ALL ON FUNCTION public.admin_manage_admins(text, text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_manage_admins(text, text, jsonb) TO anon, authenticated;
