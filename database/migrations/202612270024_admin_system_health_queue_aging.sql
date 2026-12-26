-- Add actionable aging and ownership signals to the executive system health view.
CREATE OR REPLACE FUNCTION public.admin_get_system_health(p_token text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_started timestamptz := clock_timestamp();
  v_pending_payments integer;
  v_overdue_payments integer;
  v_urgent_support integer;
  v_unassigned_support integer;
  v_aging_support integer;
  v_pending_flags integer;
  v_aging_flags integer;
BEGIN
  IF NOT public.mcc_can_access(p_token, 'executive', 'read') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Executive dashboard access required');
  END IF;

  IF public.mcc_can_access(p_token, 'finance', 'read') THEN
    SELECT count(*) FILTER (WHERE status = 'pending'),
           count(*) FILTER (WHERE status = 'pending' AND created_at < now() - interval '30 minutes')
      INTO v_pending_payments, v_overdue_payments
    FROM public.payments WHERE purpose <> 'support_tip';
  END IF;
  IF public.mcc_can_access(p_token, 'customer_success', 'read') THEN
    SELECT count(*) FILTER (WHERE priority = 'urgent'),
           count(*) FILTER (WHERE assigned_to IS NULL),
           count(*) FILTER (WHERE created_at < now() - interval '24 hours')
      INTO v_urgent_support, v_unassigned_support, v_aging_support
    FROM public.admin_support_cases
    WHERE status NOT IN ('resolved', 'closed');
  END IF;
  IF public.mcc_can_access(p_token, 'trust_safety', 'read') THEN
    SELECT count(*),
           count(*) FILTER (WHERE created_at < now() - interval '24 hours')
      INTO v_pending_flags, v_aging_flags
    FROM public.flags WHERE status = 'pending';
  END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'database_latency_ms', round((extract(epoch FROM clock_timestamp() - v_started) * 1000)::numeric, 1),
    'queues', jsonb_build_object(
      'pending_payments', v_pending_payments,
      'overdue_payments', v_overdue_payments,
      'urgent_support_cases', v_urgent_support,
      'unassigned_support_cases', v_unassigned_support,
      'support_cases_over_24h', v_aging_support,
      'pending_flags', v_pending_flags,
      'flags_over_24h', v_aging_flags
    ),
    'checked_at', clock_timestamp()
  );
END;
$$;

REVOKE ALL ON FUNCTION public.admin_get_system_health(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_get_system_health(text) TO anon, authenticated;
