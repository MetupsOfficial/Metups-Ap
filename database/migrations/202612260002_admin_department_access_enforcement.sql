-- Expand the existing MCC department permissions to cover every dashboard
-- area, seed role presets, and enforce those grants inside admin RPCs.

ALTER TABLE public.mcc_admin_permissions
  DROP CONSTRAINT IF EXISTS mcc_admin_permissions_department_check;
ALTER TABLE public.mcc_admin_permissions
  ADD CONSTRAINT mcc_admin_permissions_department_check
  CHECK (department IN (
    'executive', 'marketplace', 'people', 'customer_success', 'growth',
    'intelligence', 'knowledge', 'decisions', 'roadmap', 'trust_safety',
    'finance', 'ai', 'whatsapp_operations', 'release_management', 'audit'
  ));

-- Role presets preserve the current dashboard's broad Admin, Moderator, and
-- Analyst defaults. Super Admin remains an unconditional bypass in mcc_can_access.
INSERT INTO public.mcc_admin_permissions
  (admin_id, department, can_read, can_create, can_update, can_delete)
SELECT p.id, d.department,
       true,
       d.department <> 'executive',
       d.department <> 'executive',
       d.department IN ('marketplace', 'people', 'customer_success', 'growth',
                        'intelligence', 'knowledge', 'decisions', 'roadmap',
                        'trust_safety')
FROM public.profiles p
CROSS JOIN (VALUES
  ('executive'), ('marketplace'), ('people'), ('customer_success'), ('growth'),
  ('intelligence'), ('knowledge'), ('decisions'), ('roadmap'), ('trust_safety'),
  ('finance'), ('ai'), ('whatsapp_operations'), ('release_management'), ('audit')
) AS d(department)
WHERE p.admin_role = 1
ON CONFLICT (admin_id, department) DO NOTHING;

INSERT INTO public.mcc_admin_permissions
  (admin_id, department, can_read, can_create, can_update, can_delete)
SELECT p.id, d.department, true, false, d.department IN ('marketplace', 'trust_safety'), false
FROM public.profiles p
CROSS JOIN (VALUES ('executive'), ('marketplace'), ('trust_safety')) AS d(department)
WHERE p.admin_role = 2
ON CONFLICT (admin_id, department) DO NOTHING;

INSERT INTO public.mcc_admin_permissions
  (admin_id, department, can_read, can_create, can_update, can_delete)
SELECT p.id, 'executive', true, false, false, false
FROM public.profiles p
WHERE p.admin_role = 3
ON CONFLICT (admin_id, department) DO NOTHING;

CREATE OR REPLACE FUNCTION public.mcc_manage_admin_permissions(
  p_token text, p_admin_id uuid, p_permissions jsonb DEFAULT '[]'::jsonb
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_admin record; v_permission jsonb; v_department text;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND OR v_admin.admin_role <> 0 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Only a Super Admin can assign department access');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.profiles WHERE id = p_admin_id AND admin_role IS NOT NULL) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Admin profile not found');
  END IF;

  DELETE FROM public.mcc_admin_permissions WHERE admin_id = p_admin_id;
  FOR v_permission IN SELECT * FROM jsonb_array_elements(COALESCE(p_permissions, '[]'::jsonb)) LOOP
    v_department := v_permission->>'department';
    IF v_department IN (
      'executive', 'marketplace', 'people', 'customer_success', 'growth',
      'intelligence', 'knowledge', 'decisions', 'roadmap', 'trust_safety',
      'finance', 'ai', 'whatsapp_operations', 'release_management', 'audit'
    ) AND COALESCE((v_permission->>'read')::boolean, false) THEN
      INSERT INTO public.mcc_admin_permissions
        (admin_id, department, can_read, can_create, can_update, can_delete, created_by, updated_by)
      VALUES
        (p_admin_id, v_department, true,
         COALESCE((v_permission->>'create')::boolean, false),
         COALESCE((v_permission->>'update')::boolean, false),
         COALESCE((v_permission->>'delete')::boolean, false),
         v_admin.admin_id, v_admin.admin_id);
    END IF;
  END LOOP;
  INSERT INTO public.audit_log (admin_id, admin_name, action, target_type, target_id, details)
  VALUES (v_admin.admin_id, v_admin.admin_name, 'mcc_assign_permissions', 'profile', p_admin_id::text,
          jsonb_build_object('permissions', p_permissions));
  RETURN jsonb_build_object('ok', true);
END;
$$;

CREATE OR REPLACE FUNCTION public.mcc_apply_admin_role_preset(p_admin_id uuid, p_role integer)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  DELETE FROM public.mcc_admin_permissions WHERE admin_id = p_admin_id;
  IF p_role = 1 THEN
    INSERT INTO public.mcc_admin_permissions
      (admin_id, department, can_read, can_create, can_update, can_delete)
    SELECT p_admin_id, d.department, true, d.department <> 'executive', d.department <> 'executive',
      d.department IN ('marketplace', 'people', 'customer_success', 'growth', 'intelligence',
                       'knowledge', 'decisions', 'roadmap', 'trust_safety')
    FROM (VALUES
      ('executive'), ('marketplace'), ('people'), ('customer_success'), ('growth'),
      ('intelligence'), ('knowledge'), ('decisions'), ('roadmap'), ('trust_safety'),
      ('finance'), ('ai'), ('whatsapp_operations'), ('release_management'), ('audit')
    ) AS d(department);
  ELSIF p_role = 2 THEN
    INSERT INTO public.mcc_admin_permissions
      (admin_id, department, can_read, can_create, can_update, can_delete)
    SELECT p_admin_id, d.department, true, false, d.department IN ('marketplace', 'trust_safety'), false
    FROM (VALUES ('executive'), ('marketplace'), ('trust_safety')) AS d(department);
  ELSIF p_role = 3 THEN
    INSERT INTO public.mcc_admin_permissions
      (admin_id, department, can_read, can_create, can_update, can_delete)
    VALUES (p_admin_id, 'executive', true, false, false, false);
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.mcc_apply_admin_role_preset(uuid, integer) FROM PUBLIC, anon, authenticated;

-- Keep the existing implementations intact under private names. Public RPC
-- names below become permission-checking wrappers.
ALTER FUNCTION public.admin_get_analytics(text, integer) RENAME TO admin_get_analytics_unchecked;
ALTER FUNCTION public.admin_get_users(text, text, integer, integer) RENAME TO admin_get_users_unchecked;
ALTER FUNCTION public.admin_get_listings(text, text, text, integer, integer) RENAME TO admin_get_listings_unchecked;
ALTER FUNCTION public.admin_action(text, text, text, text, jsonb) RENAME TO admin_action_unchecked;
ALTER FUNCTION public.admin_get_audit(text, integer) RENAME TO admin_get_audit_unchecked;
ALTER FUNCTION public.admin_mark_listing_sold(text, uuid) RENAME TO admin_mark_listing_sold_unchecked;
ALTER FUNCTION public.admin_get_supporters(text, text, integer) RENAME TO admin_get_supporters_unchecked;
ALTER FUNCTION public.admin_verify_support(text, uuid, text) RENAME TO admin_verify_support_unchecked;
ALTER FUNCTION public.admin_get_payments(text, text, integer) RENAME TO admin_get_payments_unchecked;
ALTER FUNCTION public.admin_get_feature_flags(text) RENAME TO admin_get_feature_flags_unchecked;
ALTER FUNCTION public.admin_set_feature_flag(text, text, boolean) RENAME TO admin_set_feature_flag_unchecked;
ALTER FUNCTION public.admin_get_test_accounts(text, text) RENAME TO admin_get_test_accounts_unchecked;
ALTER FUNCTION public.admin_set_account_feature(text, uuid, text, boolean) RENAME TO admin_set_account_feature_unchecked;
ALTER FUNCTION public.admin_get_whatsapp_stats(text, integer) RENAME TO admin_get_whatsapp_stats_unchecked;
ALTER FUNCTION public.admin_get_unposted_listings(text, integer) RENAME TO admin_get_unposted_listings_unchecked;
ALTER FUNCTION public.admin_mark_whatsapp_posted(text, uuid) RENAME TO admin_mark_whatsapp_posted_unchecked;
ALTER FUNCTION public.admin_mark_whatsapp_skipped(text, uuid) RENAME TO admin_mark_whatsapp_skipped_unchecked;
ALTER FUNCTION public.admin_manage_admins(text, text, jsonb) RENAME TO admin_manage_admins_unchecked;
ALTER FUNCTION public.admin_get_flags(text, text, integer) RENAME TO admin_get_flags_unchecked;
ALTER FUNCTION public.admin_verify_paid_payment(text, uuid, text) RENAME TO admin_verify_paid_payment_unchecked;

REVOKE ALL ON FUNCTION public.admin_get_analytics_unchecked(text, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_get_users_unchecked(text, text, integer, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_get_listings_unchecked(text, text, text, integer, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_action_unchecked(text, text, text, text, jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_get_audit_unchecked(text, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_mark_listing_sold_unchecked(text, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_get_supporters_unchecked(text, text, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_verify_support_unchecked(text, uuid, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_get_payments_unchecked(text, text, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_get_feature_flags_unchecked(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_set_feature_flag_unchecked(text, text, boolean) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_get_test_accounts_unchecked(text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_set_account_feature_unchecked(text, uuid, text, boolean) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_get_whatsapp_stats_unchecked(text, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_get_unposted_listings_unchecked(text, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_mark_whatsapp_posted_unchecked(text, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_mark_whatsapp_skipped_unchecked(text, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_manage_admins_unchecked(text, text, jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_get_flags_unchecked(text, text, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_verify_paid_payment_unchecked(text, uuid, text) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.admin_get_analytics(p_token text, p_days integer DEFAULT 30)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT public.mcc_can_access(p_token, 'executive', 'read') THEN RETURN jsonb_build_object('ok', false, 'error', 'Executive dashboard access required'); END IF;
  RETURN public.admin_get_analytics_unchecked(p_token, p_days);
END; $$;

CREATE OR REPLACE FUNCTION public.admin_get_users(p_token text, p_search text DEFAULT '', p_page integer DEFAULT 0, p_limit integer DEFAULT 25)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT public.mcc_can_access(p_token, 'people', 'read') THEN RETURN jsonb_build_object('ok', false, 'error', 'People access required'); END IF;
  RETURN public.admin_get_users_unchecked(p_token, p_search, p_page, p_limit);
END; $$;

CREATE OR REPLACE FUNCTION public.admin_get_listings(p_token text, p_search text DEFAULT '', p_status text DEFAULT 'all', p_page integer DEFAULT 0, p_limit integer DEFAULT 25)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT public.mcc_can_access(p_token, 'marketplace', 'read') THEN RETURN jsonb_build_object('ok', false, 'error', 'Marketplace access required'); END IF;
  RETURN public.admin_get_listings_unchecked(p_token, p_search, p_status, p_page, p_limit);
END; $$;

CREATE OR REPLACE FUNCTION public.admin_action(p_token text, p_action text, p_target_type text DEFAULT NULL, p_target_id text DEFAULT NULL, p_details jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_department text;
BEGIN
  v_department := CASE p_action
    WHEN 'ban_user' THEN 'people' WHEN 'unban_user' THEN 'people'
    WHEN 'remove_listing' THEN 'marketplace' WHEN 'restore_listing' THEN 'marketplace'
    WHEN 'resolve_flag' THEN 'trust_safety' ELSE NULL END;
  IF v_department IS NULL OR NOT public.mcc_can_access(p_token, v_department, 'update') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'You do not have permission for this action');
  END IF;
  RETURN public.admin_action_unchecked(p_token, p_action, p_target_type, p_target_id, p_details);
END; $$;

CREATE OR REPLACE FUNCTION public.admin_get_audit(p_token text, p_page integer DEFAULT 0)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT public.mcc_can_access(p_token, 'audit', 'read') THEN RETURN jsonb_build_object('ok', false, 'error', 'Audit access required'); END IF;
  RETURN public.admin_get_audit_unchecked(p_token, p_page);
END; $$;

CREATE OR REPLACE FUNCTION public.admin_mark_listing_sold(p_token text, p_listing_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT public.mcc_can_access(p_token, 'marketplace', 'update') THEN RETURN jsonb_build_object('ok', false, 'error', 'Marketplace update access required'); END IF;
  RETURN public.admin_mark_listing_sold_unchecked(p_token, p_listing_id);
END; $$;

CREATE OR REPLACE FUNCTION public.admin_get_supporters(p_token text, p_status text DEFAULT 'all', p_page integer DEFAULT 0)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT public.mcc_can_access(p_token, 'finance', 'read') THEN RETURN jsonb_build_object('ok', false, 'error', 'Finance access required'); END IF;
  RETURN public.admin_get_supporters_unchecked(p_token, p_status, p_page);
END; $$;

CREATE OR REPLACE FUNCTION public.admin_verify_support(p_token text, p_payment_id uuid, p_action text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT public.mcc_can_access(p_token, 'finance', 'update') THEN RETURN jsonb_build_object('ok', false, 'error', 'Finance update access required'); END IF;
  RETURN public.admin_verify_support_unchecked(p_token, p_payment_id, p_action);
END; $$;

CREATE OR REPLACE FUNCTION public.admin_get_payments(p_token text, p_purpose text DEFAULT NULL, p_page integer DEFAULT 0)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT public.mcc_can_access(p_token, 'finance', 'read') THEN RETURN jsonb_build_object('ok', false, 'error', 'Finance access required'); END IF;
  RETURN public.admin_get_payments_unchecked(p_token, p_purpose, p_page);
END; $$;

CREATE OR REPLACE FUNCTION public.admin_get_feature_flags(p_token text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT public.mcc_can_access(p_token, 'release_management', 'read') THEN RETURN jsonb_build_object('ok', false, 'error', 'Feature management access required'); END IF;
  RETURN public.admin_get_feature_flags_unchecked(p_token);
END; $$;

CREATE OR REPLACE FUNCTION public.admin_set_feature_flag(p_token text, p_key text, p_enabled boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_admin record;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'Unauthorized'); END IF;
  IF NOT public.mcc_can_access(p_token, 'release_management', 'update') THEN RETURN jsonb_build_object('ok', false, 'error', 'Feature management update access required'); END IF;
  UPDATE public.feature_flags SET enabled = p_enabled, updated_at = now() WHERE key = p_key;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'Unknown feature flag'); END IF;
  INSERT INTO public.audit_log (admin_id, admin_name, action, target_type, target_id, details)
  VALUES (v_admin.admin_id, v_admin.admin_name, 'set_feature_flag', 'feature_flag', p_key,
    jsonb_build_object('enabled', p_enabled));
  RETURN jsonb_build_object('ok', true);
END; $$;

CREATE OR REPLACE FUNCTION public.admin_get_test_accounts(p_token text, p_query text DEFAULT '')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_admin record; v_accounts jsonb;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'Unauthorized'); END IF;
  IF NOT public.mcc_can_access(p_token, 'release_management', 'read') THEN RETURN jsonb_build_object('ok', false, 'error', 'Feature management access required'); END IF;
  SELECT COALESCE(jsonb_agg(jsonb_build_object('id', x.id, 'name', x.name, 'email', x.email, 'overrides', x.overrides)
    ORDER BY x.name), '[]'::jsonb) INTO v_accounts
  FROM (
    SELECT p.id, COALESCE(p.full_name, p.email, 'Account') AS name, p.email,
      COALESCE((SELECT jsonb_object_agg(o.feature_key, o.enabled)
        FROM public.profile_feature_overrides o WHERE o.user_id = p.id), '{}'::jsonb) AS overrides
    FROM public.profiles p
    WHERE COALESCE(p.full_name, '') ILIKE '%' || COALESCE(p_query, '') || '%'
       OR COALESCE(p.email, '') ILIKE '%' || COALESCE(p_query, '') || '%'
    ORDER BY p.created_at DESC LIMIT 50
  ) x;
  RETURN jsonb_build_object('ok', true, 'accounts', v_accounts,
    'features', (SELECT COALESCE(jsonb_agg(to_jsonb(f) ORDER BY f.key), '[]'::jsonb) FROM public.feature_flags f));
END; $$;

CREATE OR REPLACE FUNCTION public.admin_set_account_feature(p_token text, p_user_id uuid, p_key text, p_enabled boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_admin record;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'Unauthorized'); END IF;
  IF NOT public.mcc_can_access(p_token, 'release_management', 'update') THEN RETURN jsonb_build_object('ok', false, 'error', 'Feature management update access required'); END IF;
  IF NOT EXISTS (SELECT 1 FROM public.profiles WHERE id = p_user_id)
     OR NOT EXISTS (SELECT 1 FROM public.feature_flags WHERE key = p_key) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Account or feature was not found');
  END IF;
  IF p_enabled THEN
    INSERT INTO public.profile_feature_overrides (user_id, feature_key, enabled, granted_by)
    VALUES (p_user_id, p_key, true, v_admin.admin_id)
    ON CONFLICT (user_id, feature_key) DO UPDATE
      SET enabled = true, granted_by = EXCLUDED.granted_by, updated_at = now();
  ELSE
    DELETE FROM public.profile_feature_overrides WHERE user_id = p_user_id AND feature_key = p_key;
  END IF;
  INSERT INTO public.audit_log (admin_id, admin_name, action, target_type, target_id, details)
  VALUES (v_admin.admin_id, v_admin.admin_name, 'set_account_feature', 'profile', p_user_id::text,
    jsonb_build_object('feature_key', p_key, 'enabled', p_enabled));
  RETURN jsonb_build_object('ok', true);
END; $$;

CREATE OR REPLACE FUNCTION public.admin_get_whatsapp_stats(p_token text, p_days integer DEFAULT 30)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT public.mcc_can_access(p_token, 'whatsapp_operations', 'read') THEN RETURN jsonb_build_object('ok', false, 'error', 'WhatsApp operations access required'); END IF;
  RETURN public.admin_get_whatsapp_stats_unchecked(p_token, p_days);
END; $$;

CREATE OR REPLACE FUNCTION public.admin_get_unposted_listings(p_token text, p_page integer DEFAULT 0)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT public.mcc_can_access(p_token, 'whatsapp_operations', 'read') THEN RETURN jsonb_build_object('ok', false, 'error', 'WhatsApp operations access required'); END IF;
  RETURN public.admin_get_unposted_listings_unchecked(p_token, p_page);
END; $$;

CREATE OR REPLACE FUNCTION public.admin_mark_whatsapp_posted(p_token text, p_product_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT public.mcc_can_access(p_token, 'whatsapp_operations', 'update') THEN RETURN jsonb_build_object('ok', false, 'error', 'WhatsApp operations update access required'); END IF;
  RETURN public.admin_mark_whatsapp_posted_unchecked(p_token, p_product_id);
END; $$;

CREATE OR REPLACE FUNCTION public.admin_mark_whatsapp_skipped(p_token text, p_product_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT public.mcc_can_access(p_token, 'whatsapp_operations', 'update') THEN RETURN jsonb_build_object('ok', false, 'error', 'WhatsApp operations update access required'); END IF;
  RETURN public.admin_mark_whatsapp_skipped_unchecked(p_token, p_product_id);
END; $$;

CREATE OR REPLACE FUNCTION public.admin_manage_admins(p_token text, p_action text, p_target jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_admin record; v_result jsonb; v_profile_id uuid; v_role integer;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'Unauthorized'); END IF;
  IF p_action = 'list' AND v_admin.admin_role <> 0 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Only a Super Admin can view administrator accounts');
  END IF;
  -- The underlying function retains the stronger Super Admin check for every
  -- grant, role change, and removal operation.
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
      DELETE FROM public.mcc_admin_permissions WHERE admin_id = NULLIF(p_target->>'id', '')::uuid;
    END IF;
  END IF;
  RETURN v_result;
END; $$;

CREATE OR REPLACE FUNCTION public.admin_get_flags(p_token text, p_status text DEFAULT 'pending', p_page integer DEFAULT 0)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT public.mcc_can_access(p_token, 'trust_safety', 'read') THEN RETURN jsonb_build_object('ok', false, 'error', 'Trust and safety access required'); END IF;
  RETURN public.admin_get_flags_unchecked(p_token, p_status, p_page);
END; $$;

CREATE OR REPLACE FUNCTION public.admin_verify_paid_payment(p_token text, p_payment_id uuid, p_action text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT public.mcc_can_access(p_token, 'finance', 'update') THEN RETURN jsonb_build_object('ok', false, 'error', 'Finance update access required'); END IF;
  RETURN public.admin_verify_paid_payment_unchecked(p_token, p_payment_id, p_action);
END; $$;

REVOKE ALL ON FUNCTION public.admin_get_analytics(text, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_get_users(text, text, integer, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_get_listings(text, text, text, integer, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_action(text, text, text, text, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_get_audit(text, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_mark_listing_sold(text, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_get_supporters(text, text, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_verify_support(text, uuid, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_get_payments(text, text, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_get_feature_flags(text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_set_feature_flag(text, text, boolean) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_get_test_accounts(text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_set_account_feature(text, uuid, text, boolean) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_get_whatsapp_stats(text, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_get_unposted_listings(text, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_mark_whatsapp_posted(text, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_mark_whatsapp_skipped(text, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_manage_admins(text, text, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_get_flags(text, text, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_verify_paid_payment(text, uuid, text) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.admin_get_analytics(text, integer) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_users(text, text, integer, integer) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_listings(text, text, text, integer, integer) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_action(text, text, text, text, jsonb) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_audit(text, integer) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_mark_listing_sold(text, uuid) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_supporters(text, text, integer) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_verify_support(text, uuid, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_payments(text, text, integer) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_feature_flags(text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_set_feature_flag(text, text, boolean) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_test_accounts(text, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_set_account_feature(text, uuid, text, boolean) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_whatsapp_stats(text, integer) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_unposted_listings(text, integer) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_mark_whatsapp_posted(text, uuid) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_mark_whatsapp_skipped(text, uuid) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_manage_admins(text, text, jsonb) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_flags(text, text, integer) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_verify_paid_payment(text, uuid, text) TO anon, authenticated;
