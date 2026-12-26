-- Make the existing 24-hour support aging target directly filterable.
CREATE OR REPLACE FUNCTION public.admin_support_list_cases_scoped(
  p_token text,
  p_search text DEFAULT '',
  p_status text DEFAULT 'all',
  p_priority text DEFAULT 'all',
  p_page integer DEFAULT 0,
  p_assigned_admin_id uuid DEFAULT NULL,
  p_mine boolean DEFAULT false
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record;
  v_rows jsonb;
  v_total bigint;
  v_page integer := GREATEST(COALESCE(p_page, 0), 0);
  v_search text := NULLIF(trim(COALESCE(p_search, '')), '');
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND OR NOT public.mcc_can_access(p_token, 'customer_success', 'read') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Customer success read access required');
  END IF;

  SELECT count(*) INTO v_total
  FROM public.admin_support_cases c
  WHERE (p_status IS NULL OR p_status = 'all' OR p_status = 'over_24h' OR c.status = p_status)
    AND (COALESCE(p_status, 'all') <> 'over_24h' OR
         (c.status NOT IN ('resolved', 'closed') AND c.created_at < now() - interval '24 hours'))
    AND (p_priority IS NULL OR p_priority = 'all' OR c.priority = p_priority)
    AND (p_assigned_admin_id IS NULL OR c.assigned_to = p_assigned_admin_id)
    AND (NOT COALESCE(p_mine, false) OR c.assigned_to = v_admin.admin_id)
    AND (v_search IS NULL OR c.subject ILIKE '%' || v_search || '%'
      OR c.requester_name ILIKE '%' || v_search || '%'
      OR COALESCE(c.requester_email, '') ILIKE '%' || v_search || '%'
      OR c.description ILIKE '%' || v_search || '%');

  SELECT COALESCE(jsonb_agg(row_to_json(r) ORDER BY r.updated_at DESC, r.id DESC), '[]'::jsonb)
    INTO v_rows
  FROM (
    SELECT c.id, c.subject, c.requester_name, c.requester_email, c.category,
      c.status, c.priority, c.assigned_to, c.source,
      COALESCE(a.full_name, a.email) AS assignee_name,
      c.created_at, c.updated_at
    FROM public.admin_support_cases c
    LEFT JOIN public.profiles a ON a.id = c.assigned_to
    WHERE (p_status IS NULL OR p_status = 'all' OR p_status = 'over_24h' OR c.status = p_status)
      AND (COALESCE(p_status, 'all') <> 'over_24h' OR
           (c.status NOT IN ('resolved', 'closed') AND c.created_at < now() - interval '24 hours'))
      AND (p_priority IS NULL OR p_priority = 'all' OR c.priority = p_priority)
      AND (p_assigned_admin_id IS NULL OR c.assigned_to = p_assigned_admin_id)
      AND (NOT COALESCE(p_mine, false) OR c.assigned_to = v_admin.admin_id)
      AND (v_search IS NULL OR c.subject ILIKE '%' || v_search || '%'
        OR c.requester_name ILIKE '%' || v_search || '%'
        OR COALESCE(c.requester_email, '') ILIKE '%' || v_search || '%'
        OR c.description ILIKE '%' || v_search || '%')
    ORDER BY c.updated_at DESC, c.id DESC
    LIMIT 30 OFFSET v_page * 30
  ) r;

  RETURN jsonb_build_object(
    'ok', true, 'cases', v_rows, 'total', v_total, 'page', v_page,
    'summary', (SELECT jsonb_build_object(
      'open', count(*) FILTER (WHERE status = 'open'),
      'in_progress', count(*) FILTER (WHERE status = 'in_progress'),
      'waiting_on_customer', count(*) FILTER (WHERE status = 'waiting_on_customer'),
      'resolved', count(*) FILTER (WHERE status = 'resolved'),
      'urgent', count(*) FILTER (WHERE priority = 'urgent' AND status NOT IN ('resolved', 'closed'))
    ) FROM public.admin_support_cases),
    'assignees', (SELECT COALESCE(jsonb_agg(jsonb_build_object('id', id, 'name', COALESCE(full_name, email)) ORDER BY full_name, email), '[]'::jsonb)
      FROM public.profiles WHERE admin_role IS NOT NULL AND NOT COALESCE(is_banned, false))
  );
END;
$$;

REVOKE ALL ON FUNCTION public.admin_support_list_cases_scoped(text, text, text, text, integer, uuid, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_support_list_cases_scoped(text, text, text, text, integer, uuid, boolean) TO anon, authenticated;
