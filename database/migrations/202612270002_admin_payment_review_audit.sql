-- Require a staff reason for every payment decision and store it in audit_log.
CREATE OR REPLACE FUNCTION public.admin_review_payment(
  p_token text,
  p_payment_id uuid,
  p_action text,
  p_reason text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record;
  v_payment public.payments%ROWTYPE;
  v_result jsonb;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Invalid or expired session');
  END IF;
  IF NOT public.mcc_can_access(p_token, 'finance', 'update') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Finance update access required');
  END IF;
  IF p_action NOT IN ('verify', 'reject') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Invalid payment action');
  END IF;
  IF length(trim(COALESCE(p_reason, ''))) < 8 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Enter a review reason of at least 8 characters');
  END IF;

  SELECT * INTO v_payment FROM public.payments WHERE id = p_payment_id;
  IF NOT FOUND OR v_payment.status <> 'pending' THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Payment is not pending');
  END IF;

  IF v_payment.purpose = 'support_tip' THEN
    v_result := public.admin_verify_support_unchecked(p_token, p_payment_id, p_action);
  ELSE
    v_result := public.admin_verify_paid_payment_unchecked(p_token, p_payment_id, p_action);
  END IF;

  IF COALESCE((v_result->>'ok')::boolean, false) THEN
    INSERT INTO public.audit_log
      (admin_id, admin_name, action, target_type, target_id, details)
    VALUES
      (v_admin.admin_id, v_admin.admin_name,
       CASE WHEN p_action = 'verify' THEN 'payment_verified' ELSE 'payment_rejected' END,
       'payment', p_payment_id::text,
       jsonb_build_object('purpose', v_payment.purpose,
                          'amount', v_payment.amount,
                          'currency', v_payment.currency,
                          'reason', trim(p_reason)));
  END IF;
  RETURN v_result;
END;
$$;

-- Older clients cannot bypass the reason requirement by calling the legacy
-- decision RPCs directly. Updated staff tools use admin_review_payment.
CREATE OR REPLACE FUNCTION public.admin_verify_support(p_token text, p_payment_id uuid, p_action text)
RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  SELECT public.admin_review_payment(p_token, p_payment_id, p_action, '')
$$;

CREATE OR REPLACE FUNCTION public.admin_verify_paid_payment(p_token text, p_payment_id uuid, p_action text)
RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  SELECT public.admin_review_payment(p_token, p_payment_id, p_action, '')
$$;

REVOKE ALL ON FUNCTION public.admin_review_payment(text, uuid, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_review_payment(text, uuid, text, text) TO anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_verify_support(text, uuid, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_verify_paid_payment(text, uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_verify_support(text, uuid, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_verify_paid_payment(text, uuid, text) TO anon, authenticated;
