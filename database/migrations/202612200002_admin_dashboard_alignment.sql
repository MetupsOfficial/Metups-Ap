-- Align the admin dashboard RPCs with the current profile-based admin model
-- and the public schema used by the dashboard.

ALTER TABLE public.flags
  ADD COLUMN IF NOT EXISTS reviewed_by uuid REFERENCES public.profiles(id),
  ADD COLUMN IF NOT EXISTS reviewed_at timestamptz;

CREATE OR REPLACE FUNCTION public.admin_get_users(
  p_token text,
  p_search text DEFAULT '',
  p_page integer DEFAULT 0,
  p_limit integer DEFAULT 25
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record;
  v_users jsonb;
  v_total bigint;
  v_search text := COALESCE(p_search, '');
  v_limit integer := GREATEST(1, LEAST(COALESCE(p_limit, 25), 100));
  v_page integer := GREATEST(COALESCE(p_page, 0), 0);
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'Unauthorized'); END IF;

  SELECT count(*) INTO v_total
  FROM public.profiles p
  WHERE v_search = '' OR p.full_name ILIKE '%' || v_search || '%'
    OR p.email ILIKE '%' || v_search || '%' OR p.city ILIKE '%' || v_search || '%';

  SELECT COALESCE(jsonb_agg(row_to_json(r)), '[]'::jsonb) INTO v_users
  FROM (
    SELECT p.id, p.full_name AS name, p.email, p.city,
      to_char(p.created_at, 'DD Mon YYYY') AS created_at,
      (SELECT count(*) FROM public.products pr WHERE pr.seller_id = p.id) AS listings,
      (SELECT count(*) FROM public.products pr WHERE pr.seller_id = p.id AND pr.sold) AS sales,
      COALESCE(p.is_banned, false) AS is_banned,
      COALESCE(p.is_active, true) AS is_active
    FROM public.profiles p
    WHERE v_search = '' OR p.full_name ILIKE '%' || v_search || '%'
      OR p.email ILIKE '%' || v_search || '%' OR p.city ILIKE '%' || v_search || '%'
    ORDER BY p.created_at DESC
    LIMIT v_limit OFFSET v_page * v_limit
  ) r;

  RETURN jsonb_build_object('ok', true, 'users', v_users, 'total', v_total);
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_action(
  p_token text,
  p_action text,
  p_target_type text DEFAULT NULL,
  p_target_id text DEFAULT NULL,
  p_details jsonb DEFAULT '{}'::jsonb
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record;
  v_flag public.flags%ROWTYPE;
  v_resolution text;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'Unauthorized'); END IF;

  IF p_action = 'ban_user' THEN
    UPDATE public.profiles SET is_banned = true, is_active = false,
      banned_reason = NULLIF(p_details->>'reason', ''), banned_at = now()
    WHERE id = p_target_id::uuid;
    IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'User not found'); END IF;
  ELSIF p_action = 'unban_user' THEN
    UPDATE public.profiles SET is_banned = false, is_active = true,
      banned_reason = NULL, banned_at = NULL
    WHERE id = p_target_id::uuid;
    IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'User not found'); END IF;
  ELSIF p_action = 'remove_listing' THEN
    UPDATE public.products SET is_active = false WHERE id = p_target_id::uuid;
    IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'Listing not found'); END IF;
  ELSIF p_action = 'restore_listing' THEN
    UPDATE public.products SET is_active = true WHERE id = p_target_id::uuid;
    IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'Listing not found'); END IF;
  ELSIF p_action = 'resolve_flag' THEN
    v_resolution := p_details->>'resolution';
    IF v_resolution IS NULL OR v_resolution NOT IN ('approved', 'removed') THEN
      RETURN jsonb_build_object('ok', false, 'error', 'Invalid flag resolution');
    END IF;
    UPDATE public.flags SET status = v_resolution, reviewed_by = v_admin.admin_id, reviewed_at = now()
      WHERE id = p_target_id::uuid RETURNING * INTO v_flag;
    IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'Flag not found'); END IF;
    IF v_resolution = 'removed' AND v_flag.product_id IS NOT NULL THEN
      UPDATE public.products SET is_active = false WHERE id = v_flag.product_id;
    END IF;
  ELSE
    RETURN jsonb_build_object('ok', false, 'error', 'Unknown action: ' || COALESCE(p_action, ''));
  END IF;
  INSERT INTO public.audit_log (admin_id, admin_name, action, target_type, target_id, details)
  VALUES (v_admin.admin_id, v_admin.admin_name, p_action, p_target_type, p_target_id, COALESCE(p_details, '{}'::jsonb));
  RETURN jsonb_build_object('ok', true);
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_get_audit(
  p_token text,
  p_page integer DEFAULT 0
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record;
  v_rows jsonb;
  v_total bigint;
  v_page integer := GREATEST(COALESCE(p_page, 0), 0);
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'Unauthorized'); END IF;
  SELECT count(*) INTO v_total FROM public.audit_log;
  SELECT COALESCE(jsonb_agg(row_to_json(r)), '[]'::jsonb) INTO v_rows
  FROM (
    SELECT al.id, COALESCE(al.admin_name, p.full_name, p.email, 'System') AS admin,
      al.action, COALESCE(al.target_type, '') || ':' || COALESCE(al.target_id, '—') AS target,
      al.details, al.ip_address AS ip, to_char(al.created_at, 'DD Mon YYYY HH24:MI') AS time
    FROM public.audit_log al
    LEFT JOIN public.profiles p ON p.id = al.admin_id
    ORDER BY al.created_at DESC
    LIMIT 50 OFFSET v_page * 50
  ) r;
  RETURN jsonb_build_object('ok', true, 'logs', v_rows, 'total', v_total);
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_get_analytics(
  p_token text,
  p_days integer DEFAULT 30
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record;
  v_kpis jsonb;
  v_growth jsonb;
  v_by_category jsonb;
  v_by_city jsonb;
  v_funnel jsonb;
  v_top jsonb;
  v_days integer := GREATEST(1, LEAST(COALESCE(p_days, 30), 1825));
  v_period_start timestamptz;
  v_prev_start timestamptz;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'Unauthorized'); END IF;
  v_period_start := now() - make_interval(days => v_days);
  v_prev_start := now() - make_interval(days => v_days * 2);

  SELECT jsonb_build_object(
    'total_users', (SELECT count(*) FROM public.profiles),
    'active_listings', (SELECT count(*) FROM public.products WHERE is_active AND NOT sold),
    'total_listings', (SELECT count(*) FROM public.products),
    'total_messages', (SELECT count(*) FROM public.messages),
    'items_sold', (SELECT count(*) FROM public.products WHERE sold),
    'week_signups', (SELECT count(*) FROM public.profiles WHERE created_at >= now() - interval '7 days'),
    'conversion_rate', round(coalesce((SELECT count(*) FROM public.products WHERE sold)::numeric / NULLIF((SELECT count(*) FROM public.products), 0) * 100, 0), 1),
    'total_sold_value', coalesce((SELECT sum(COALESCE(sold_price, price)) FROM public.products WHERE sold), 0),
    'pending_flags', (SELECT count(*) FROM public.flags WHERE status = 'pending'),
    'new_users_period', (SELECT count(*) FROM public.profiles WHERE created_at >= v_period_start),
    'prev_users_period', (SELECT count(*) FROM public.profiles WHERE created_at >= v_prev_start AND created_at < v_period_start),
    'new_listings_period', (SELECT count(*) FROM public.products WHERE created_at >= v_period_start),
    'prev_listings_period', (SELECT count(*) FROM public.products WHERE created_at >= v_prev_start AND created_at < v_period_start)
  ) INTO v_kpis;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'day', to_char(d.day, 'YYYY-MM-DD'), 'users', COALESCE(u.cnt, 0),
    'listings', COALESCE(l.cnt, 0), 'messages', COALESCE(m.cnt, 0)
  ) ORDER BY d.day), '[]'::jsonb) INTO v_growth
  FROM generate_series(v_period_start::date, now()::date, interval '1 day') AS d(day)
  LEFT JOIN (SELECT created_at::date AS day, count(*) AS cnt FROM public.profiles GROUP BY 1) u ON u.day = d.day::date
  LEFT JOIN (SELECT created_at::date AS day, count(*) AS cnt FROM public.products GROUP BY 1) l ON l.day = d.day::date
  LEFT JOIN (SELECT sent_at::date AS day, count(*) AS cnt FROM public.messages GROUP BY 1) m ON m.day = d.day::date;

  SELECT COALESCE(jsonb_agg(jsonb_build_object('category', category, 'count', cnt) ORDER BY cnt DESC), '[]'::jsonb)
    INTO v_by_category
  FROM (SELECT COALESCE(category, 'Other') AS category, count(*) AS cnt FROM public.products WHERE is_active GROUP BY 1 LIMIT 10) q;

  SELECT COALESCE(jsonb_agg(jsonb_build_object('city', city, 'count', cnt) ORDER BY cnt DESC), '[]'::jsonb)
    INTO v_by_city
  FROM (SELECT city, count(*) AS cnt FROM public.profiles WHERE city IS NOT NULL AND city <> '' GROUP BY city ORDER BY count(*) DESC LIMIT 10) q;

  SELECT jsonb_build_object(
    'signed_up', (SELECT count(*) FROM public.profiles),
    'listed', (SELECT count(DISTINCT seller_id) FROM public.products),
    'got_message', (SELECT count(DISTINCT seller_id) FROM public.conversations),
    'sold', (SELECT count(DISTINCT seller_id) FROM public.products WHERE sold)
  ) INTO v_funnel;

  SELECT COALESCE(jsonb_agg(row_to_json(q) ORDER BY q.views DESC NULLS LAST), '[]'::jsonb) INTO v_top
  FROM (
    SELECT p.title, p.category, p.price, p.city_name AS city,
      COALESCE(p.views_count, 0) AS views,
      EXTRACT(DAY FROM now() - p.created_at)::integer AS days_listed,
      EXISTS (SELECT 1 FROM public.conversations c WHERE c.product_id = p.id) AS has_messages
    FROM public.products p WHERE p.is_active AND NOT p.sold
    ORDER BY p.views_count DESC NULLS LAST LIMIT 10
  ) q;

  RETURN jsonb_build_object('ok', true, 'kpis', v_kpis, 'growth', v_growth,
    'by_category', v_by_category, 'by_city', v_by_city, 'funnel', v_funnel, 'top_listings', v_top);
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_get_listings(
  p_token text,
  p_search text DEFAULT '',
  p_status text DEFAULT 'all',
  p_page integer DEFAULT 0,
  p_limit integer DEFAULT 25
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record;
  v_rows jsonb;
  v_total bigint;
  v_search text := COALESCE(p_search, '');
  v_status text := COALESCE(p_status, 'all');
  v_page integer := GREATEST(COALESCE(p_page, 0), 0);
  v_limit integer := GREATEST(1, LEAST(COALESCE(p_limit, 25), 100));
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'Unauthorized'); END IF;
  SELECT count(*) INTO v_total FROM public.products p
  WHERE (v_search = '' OR p.title ILIKE '%' || v_search || '%')
    AND (v_status = 'all' OR (v_status = 'active' AND p.is_active AND NOT p.sold)
      OR (v_status = 'sold' AND p.sold) OR (v_status = 'removed' AND NOT p.is_active));
  SELECT COALESCE(jsonb_agg(row_to_json(q)), '[]'::jsonb) INTO v_rows FROM (
    SELECT p.id, p.title, p.category, p.price, p.city_name AS city,
      CASE WHEN NOT p.is_active THEN 'removed' WHEN p.sold THEN 'sold' ELSE 'active' END AS status,
      COALESCE(p.views_count, 0) AS views, to_char(p.created_at, 'DD Mon YYYY') AS created_at,
      EXISTS (SELECT 1 FROM public.flags f WHERE f.product_id = p.id AND f.status = 'pending') AS flagged
    FROM public.products p
    WHERE (v_search = '' OR p.title ILIKE '%' || v_search || '%')
      AND (v_status = 'all' OR (v_status = 'active' AND p.is_active AND NOT p.sold)
        OR (v_status = 'sold' AND p.sold) OR (v_status = 'removed' AND NOT p.is_active))
    ORDER BY p.created_at DESC LIMIT v_limit OFFSET v_page * v_limit
  ) q;
  RETURN jsonb_build_object('ok', true, 'listings', v_rows, 'total', v_total);
END;
$$;

GRANT EXECUTE ON FUNCTION public.admin_get_users(text, text, integer, integer) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_action(text, text, text, text, jsonb) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_audit(text, integer) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_analytics(text, integer) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_listings(text, text, text, integer, integer) TO anon, authenticated;
