-- Add verified payment and sold-listing revenue series to executive analytics.
CREATE INDEX IF NOT EXISTS payments_verified_at_currency_idx
  ON public.payments (verified_at, currency)
  WHERE status = 'verified';
CREATE INDEX IF NOT EXISTS products_sold_at_idx
  ON public.products (sold_at)
  WHERE sold = true;

CREATE OR REPLACE FUNCTION public.admin_get_analytics(
  p_token text,
  p_days integer DEFAULT 30
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_result jsonb;
  v_revenue jsonb;
  v_by_category jsonb;
  v_cities_with_accounts integer;
  v_accounts_with_city integer;
  v_period_start timestamptz;
  v_days integer := GREATEST(1, LEAST(COALESCE(p_days, 30), 1825));
  v_payments_by_currency jsonb;
  v_payments_by_purpose jsonb;
  v_tips_by_currency jsonb;
  v_payment_series jsonb;
  v_sold_item_value numeric;
  v_sold_item_count bigint;
  v_gmv_series jsonb;
BEGIN
  IF NOT public.mcc_can_access(p_token, 'executive', 'read') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Executive dashboard access required');
  END IF;

  v_result := public.admin_get_analytics_unchecked(p_token, p_days);
  IF COALESCE((v_result->>'ok')::boolean, false) IS NOT TRUE THEN
    RETURN v_result;
  END IF;
  v_period_start := now() - make_interval(days => v_days);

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

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'purpose', purpose, 'currency', currency, 'amount', amount, 'count', payment_count
    ) ORDER BY purpose, currency), '[]'::jsonb)
    INTO v_payments_by_purpose
  FROM (
    SELECT purpose,
           COALESCE(NULLIF(upper(btrim(currency)), ''), 'USD') AS currency,
           sum(amount) AS amount, count(*) AS payment_count
    FROM public.payments
    WHERE status = 'verified' AND purpose <> 'support_tip'
      AND verified_at >= v_period_start AND verified_at <= now()
    GROUP BY purpose, 2
  ) q;
  SELECT count(DISTINCT NULLIF(btrim(city), '')),
         count(*) FILTER (WHERE NULLIF(btrim(city), '') IS NOT NULL)
    INTO v_cities_with_accounts, v_accounts_with_city
  FROM public.profiles;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'currency', currency, 'amount', amount, 'count', payment_count
    ) ORDER BY currency), '[]'::jsonb)
    INTO v_payments_by_currency
  FROM (
    SELECT COALESCE(NULLIF(upper(btrim(currency)), ''), 'USD') AS currency,
           sum(amount) AS amount, count(*) AS payment_count
    FROM public.payments
    WHERE status = 'verified' AND purpose <> 'support_tip'
      AND verified_at >= v_period_start AND verified_at <= now()
    GROUP BY 1
  ) q;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'currency', currency, 'amount', amount, 'count', payment_count
    ) ORDER BY currency), '[]'::jsonb)
    INTO v_tips_by_currency
  FROM (
    SELECT COALESCE(NULLIF(upper(btrim(currency)), ''), 'USD') AS currency,
           sum(amount) AS amount, count(*) AS payment_count
    FROM public.payments
    WHERE status = 'verified' AND purpose = 'support_tip'
      AND verified_at >= v_period_start AND verified_at <= now()
    GROUP BY 1
  ) q;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'period', to_char(bucket_start, 'YYYY-MM-DD'),
      'currency', currency,
      'amount', amount,
      'count', payment_count
    ) ORDER BY bucket_start, currency), '[]'::jsonb)
    INTO v_payment_series
  FROM (
    SELECT CASE
             WHEN v_days > 90 THEN date_trunc('month', verified_at)
             WHEN v_days > 30 THEN date_trunc('week', verified_at)
             ELSE date_trunc('day', verified_at)
           END AS bucket_start,
           COALESCE(NULLIF(upper(btrim(currency)), ''), 'USD') AS currency,
           sum(amount) AS amount,
           count(*) AS payment_count
    FROM public.payments
    WHERE status = 'verified' AND purpose <> 'support_tip'
      AND verified_at >= v_period_start AND verified_at <= now()
    GROUP BY 1, 2
  ) q;

  SELECT COALESCE(sum(COALESCE(sold_price, price)), 0), count(*)
    INTO v_sold_item_value, v_sold_item_count
  FROM public.products
  WHERE sold = true AND sold_at >= v_period_start AND sold_at <= now();

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'period', to_char(bucket_start, 'YYYY-MM-DD'),
      'currency', 'USD',
      'amount', sold_value,
      'count', sales_count
    ) ORDER BY bucket_start), '[]'::jsonb)
    INTO v_gmv_series
  FROM (
    SELECT CASE
             WHEN v_days > 90 THEN date_trunc('month', sold_at)
             WHEN v_days > 30 THEN date_trunc('week', sold_at)
             ELSE date_trunc('day', sold_at)
           END AS bucket_start,
           sum(COALESCE(sold_price, price)) AS sold_value,
           count(*) AS sales_count
    FROM public.products
    WHERE sold = true AND sold_at >= v_period_start AND sold_at <= now()
    GROUP BY 1
  ) q;

  v_revenue := jsonb_build_object(
    'payments_by_currency', v_payments_by_currency,
    'payments_by_purpose', v_payments_by_purpose,
    'tips_by_currency', v_tips_by_currency,
    'payment_series', v_payment_series,
    'sold_item_value', COALESCE(v_sold_item_value, 0),
    'sold_item_count', COALESCE(v_sold_item_count, 0),
    'gmv_series', v_gmv_series
  );
  v_result := jsonb_set(v_result, '{by_category}', v_by_category, true);
  v_result := jsonb_set(v_result, '{city_summary}', jsonb_build_object(
    'cities_with_accounts', COALESCE(v_cities_with_accounts, 0),
    'accounts_with_city', COALESCE(v_accounts_with_city, 0)
  ), true);
  RETURN jsonb_set(v_result, '{revenue}', v_revenue, true);
END;
$$;

REVOKE ALL ON FUNCTION public.admin_get_analytics(text, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_get_analytics(text, integer) TO anon, authenticated;
