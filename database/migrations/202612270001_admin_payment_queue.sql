-- Add a searchable, paginated payment operations queue for finance staff.
CREATE OR REPLACE FUNCTION public.admin_get_payment_queue(
  p_token text,
  p_status text DEFAULT 'all',
  p_purpose text DEFAULT 'all',
  p_search text DEFAULT '',
  p_page integer DEFAULT 0
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_total integer;
  v_rows jsonb;
  v_summary jsonb;
  v_search text := '%' || trim(COALESCE(p_search, '')) || '%';
BEGIN
  IF NOT public.mcc_can_access(p_token, 'finance', 'read') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Finance access required');
  END IF;
  IF COALESCE(p_status, 'all') NOT IN ('all', 'pending', 'verified', 'rejected') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Invalid payment status filter');
  END IF;

  SELECT count(*) INTO v_total
  FROM public.payments p
  WHERE p.purpose <> 'support_tip'
    AND (COALESCE(p_status, 'all') = 'all' OR p.status = p_status)
    AND (COALESCE(p_purpose, 'all') = 'all' OR p.purpose = p_purpose)
    AND (trim(COALESCE(p_search, '')) = '' OR
         concat_ws(' ', p.name, p.email, p.phone, p.purpose, p.method,
                   p.payment_method, p.reference, p.reference_number,
                   p.provider_reference)::text ILIKE v_search);

  SELECT COALESCE(jsonb_agg(to_jsonb(q) ORDER BY q.created_at DESC), '[]'::jsonb)
    INTO v_rows
  FROM (
    SELECT p.id, p.user_id, p.name, p.email, p.phone, p.amount, p.currency,
           p.purpose, p.method, p.payment_method, p.provider, p.status,
           p.reference, p.reference_number, p.provider_reference,
           p.provider_status, p.created_at, p.verified_at, p.verified_by
    FROM public.payments p
    WHERE p.purpose <> 'support_tip'
      AND (COALESCE(p_status, 'all') = 'all' OR p.status = p_status)
      AND (COALESCE(p_purpose, 'all') = 'all' OR p.purpose = p_purpose)
      AND (trim(COALESCE(p_search, '')) = '' OR
           concat_ws(' ', p.name, p.email, p.phone, p.purpose, p.method,
                     p.payment_method, p.reference, p.reference_number,
                     p.provider_reference)::text ILIKE v_search)
    ORDER BY p.created_at DESC
    OFFSET GREATEST(COALESCE(p_page, 0), 0) * 50 LIMIT 50
  ) q;

  SELECT jsonb_build_object(
    'pending', count(*) FILTER (WHERE status = 'pending'),
    'verified', count(*) FILTER (WHERE status = 'verified'),
    'rejected', count(*) FILTER (WHERE status = 'rejected'),
    'pending_amount', COALESCE(sum(amount) FILTER (WHERE status = 'pending'), 0)
  ) INTO v_summary
  FROM public.payments WHERE purpose <> 'support_tip';

  RETURN jsonb_build_object('ok', true, 'total', v_total,
                            'payments', v_rows, 'summary', v_summary);
END;
$$;

REVOKE ALL ON FUNCTION public.admin_get_payment_queue(text, text, text, text, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_get_payment_queue(text, text, text, text, integer) TO anon, authenticated;
