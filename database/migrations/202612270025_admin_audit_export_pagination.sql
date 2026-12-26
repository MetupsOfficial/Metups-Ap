-- Allow audit CSV exports to fetch all filtered rows in bounded RPC pages.
CREATE OR REPLACE FUNCTION public.admin_search_audit(
  p_token text,
  p_search text DEFAULT '',
  p_action text DEFAULT '',
  p_from date DEFAULT NULL,
  p_to date DEFAULT NULL,
  p_page integer DEFAULT 0,
  p_export boolean DEFAULT false
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_total bigint;
  v_rows jsonb;
  v_search text := '%' || trim(COALESCE(p_search, '')) || '%';
  v_action text := trim(COALESCE(p_action, ''));
  v_limit integer := CASE WHEN COALESCE(p_export, false) THEN 1000 ELSE 50 END;
  v_offset integer := CASE WHEN COALESCE(p_export, false)
    THEN GREATEST(COALESCE(p_page, 0), 0) * 1000
    ELSE GREATEST(COALESCE(p_page, 0), 0) * 50 END;
BEGIN
  IF NOT public.mcc_can_access(p_token, 'audit', 'read') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Audit access required');
  END IF;
  IF p_from IS NOT NULL AND p_to IS NOT NULL AND p_from > p_to THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Start date must be on or before end date');
  END IF;

  SELECT count(*) INTO v_total
  FROM public.audit_log al
  LEFT JOIN public.profiles p ON p.id = al.admin_id
  WHERE (trim(COALESCE(p_search, '')) = '' OR
         concat_ws(' ', COALESCE(al.admin_name, p.full_name, p.email, 'System'),
                   al.action, al.target_type, al.target_id, al.details::text,
                   al.ip_address)::text ILIKE v_search)
    AND (v_action = '' OR al.action ILIKE '%' || v_action || '%')
    AND (p_from IS NULL OR al.created_at >= p_from::timestamptz)
    AND (p_to IS NULL OR al.created_at < (p_to + 1)::timestamptz);

  SELECT COALESCE(jsonb_agg(row_to_json(r) ORDER BY r.created_at DESC, r.id DESC), '[]'::jsonb)
    INTO v_rows
  FROM (
    SELECT al.id, al.created_at,
      COALESCE(al.admin_name, p.full_name, p.email, 'System') AS admin,
      al.action,
      COALESCE(al.target_type, '') || ':' || COALESCE(al.target_id, '—') AS target,
      al.details, al.ip_address AS ip,
      to_char(al.created_at, 'DD Mon YYYY HH24:MI') AS time
    FROM public.audit_log al
    LEFT JOIN public.profiles p ON p.id = al.admin_id
    WHERE (trim(COALESCE(p_search, '')) = '' OR
           concat_ws(' ', COALESCE(al.admin_name, p.full_name, p.email, 'System'),
                     al.action, al.target_type, al.target_id, al.details::text,
                     al.ip_address)::text ILIKE v_search)
      AND (v_action = '' OR al.action ILIKE '%' || v_action || '%')
      AND (p_from IS NULL OR al.created_at >= p_from::timestamptz)
      AND (p_to IS NULL OR al.created_at < (p_to + 1)::timestamptz)
    ORDER BY al.created_at DESC, al.id DESC
    LIMIT v_limit OFFSET v_offset
  ) r;

  RETURN jsonb_build_object('ok', true, 'logs', v_rows, 'total', v_total,
    'export_limited', COALESCE(p_export, false) AND v_offset + v_limit < v_total);
END;
$$;

REVOKE ALL ON FUNCTION public.admin_search_audit(text, text, text, date, date, integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_search_audit(text, text, text, date, date, integer, boolean) TO anon, authenticated;
