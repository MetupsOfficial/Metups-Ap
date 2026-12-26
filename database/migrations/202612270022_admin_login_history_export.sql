-- Export one administrator's retained dashboard login history for security reviews.
CREATE OR REPLACE FUNCTION public.mcc_export_admin_login_history(p_token text, p_admin_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record;
  v_rows jsonb;
  v_total bigint;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND OR v_admin.admin_role <> 0 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Only a Super Admin can export administrator login history');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.profiles WHERE id = p_admin_id AND admin_role IS NOT NULL) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Administrator profile not found');
  END IF;

  SELECT count(*) INTO v_total FROM public.mcc_admin_login_activity WHERE profile_id = p_admin_id;
  SELECT COALESCE(jsonb_agg(row_to_json(login_row) ORDER BY login_row.logged_at DESC), '[]'::jsonb)
  INTO v_rows
  FROM (
    SELECT admin_name, logged_at, to_char(logged_at, 'DD Mon YYYY HH24:MI:SS TZ') AS display_time
    FROM public.mcc_admin_login_activity
    WHERE profile_id = p_admin_id
    ORDER BY logged_at DESC
    LIMIT 10000
  ) login_row;
  RETURN jsonb_build_object('ok', true, 'rows', v_rows, 'total', v_total, 'export_limited', v_total > 10000);
END;
$$;
REVOKE ALL ON FUNCTION public.mcc_export_admin_login_history(text, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mcc_export_admin_login_history(text, uuid) TO anon, authenticated;
