-- Keep executive analytics range buckets consistent with the dashboard controls
-- and return the actual highest-volume listing categories.
CREATE OR REPLACE FUNCTION public.admin_get_analytics(
  p_token text,
  p_days integer DEFAULT 30
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_result jsonb;
  v_by_category jsonb;
BEGIN
  IF NOT public.mcc_can_access(p_token, 'executive', 'read') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Executive dashboard access required');
  END IF;

  v_result := public.admin_get_analytics_unchecked(p_token, p_days);
  IF COALESCE((v_result->>'ok')::boolean, false) IS NOT TRUE THEN
    RETURN v_result;
  END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object('category', category, 'count', cnt) ORDER BY cnt DESC), '[]'::jsonb)
    INTO v_by_category
  FROM (
    SELECT COALESCE(category, 'Other') AS category, count(*) AS cnt
    FROM public.products
    WHERE is_active
    GROUP BY 1
    ORDER BY count(*) DESC, COALESCE(category, 'Other')
    LIMIT 10
  ) q;

  RETURN jsonb_set(v_result, '{by_category}', v_by_category, true);
END;
$$;

REVOKE ALL ON FUNCTION public.admin_get_analytics(text, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_get_analytics(text, integer) TO anon, authenticated;
