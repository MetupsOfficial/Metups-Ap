-- Return a paginated, immutable view of a review cycle snapshot and its decisions.
CREATE OR REPLACE FUNCTION public.mcc_get_admin_access_review_cycle(
  p_token text,
  p_cycle_id uuid,
  p_page integer DEFAULT 0,
  p_export boolean DEFAULT false
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record;
  v_cycle record;
  v_total bigint;
  v_rows jsonb;
  v_page integer := GREATEST(COALESCE(p_page, 0), 0);
  v_limit integer := CASE WHEN COALESCE(p_export, false) THEN 10000 ELSE 50 END;
  v_offset bigint := GREATEST(COALESCE(p_page, 0), 0)::bigint * 50;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND OR v_admin.admin_role <> 0 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Only a Super Admin can view access review cycle reports');
  END IF;
  SELECT id, title, due_at, created_at, created_by_name, closed_at, closed_by_name
  INTO v_cycle FROM public.mcc_admin_access_review_cycles WHERE id = p_cycle_id;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Access review cycle not found');
  END IF;

  SELECT count(*) INTO v_total FROM public.mcc_admin_access_review_cycle_items WHERE cycle_id = p_cycle_id;
  SELECT COALESCE(jsonb_agg(row_to_json(report_row) ORDER BY report_row.target_admin_name, report_row.department), '[]'::jsonb)
  INTO v_rows
  FROM (
    SELECT target_admin_name, email, department, permission_snapshot,
      CASE WHEN reviewed_at IS NULL THEN 'pending' ELSE 'reviewed' END AS review_status,
      decision, reason, reviewer_name, reviewed_at
    FROM public.mcc_admin_access_review_cycle_items
    WHERE cycle_id = p_cycle_id
    ORDER BY lower(target_admin_name), department
    LIMIT v_limit OFFSET CASE WHEN COALESCE(p_export, false) THEN 0 ELSE v_offset END
  ) report_row;
  RETURN jsonb_build_object('ok', true, 'cycle', row_to_json(v_cycle), 'rows', v_rows,
                            'total', v_total, 'page', v_page, 'page_size', v_limit,
                            'export_limited', COALESCE(p_export, false) AND v_total > v_limit);
END;
$$;
REVOKE ALL ON FUNCTION public.mcc_get_admin_access_review_cycle(text, uuid, integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mcc_get_admin_access_review_cycle(text, uuid, integer, boolean) TO anon, authenticated;
