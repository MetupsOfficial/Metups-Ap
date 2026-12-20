ALTER TABLE public.products
  ADD COLUMN IF NOT EXISTS whatsapp_group_posted_at timestamptz,
  ADD COLUMN IF NOT EXISTS whatsapp_group_skipped_at timestamptz;

CREATE INDEX IF NOT EXISTS products_whatsapp_group_queue_idx
  ON public.products (created_at DESC)
  WHERE is_active = true AND sold = false
    AND whatsapp_group_posted_at IS NULL AND whatsapp_group_skipped_at IS NULL;

CREATE OR REPLACE FUNCTION public.admin_get_unposted_listings(p_token text, p_page integer DEFAULT 0)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_auth jsonb;
  v_listings jsonb;
  v_page integer := GREATEST(COALESCE(p_page, 0), 0);
BEGIN
  v_auth := public.admin_verify(p_token);
  IF COALESCE((v_auth->>'ok')::boolean, false) IS NOT TRUE THEN
    RETURN jsonb_build_object('ok', false, 'error', COALESCE(v_auth->>'error', 'Unauthorized'));
  END IF;

  SELECT jsonb_agg(row_to_json(q) ORDER BY q.created_at DESC) INTO v_listings
  FROM (
    SELECT p.id, p.title, p.price, p.location, p.location AS city, p.condition,
           p.created_at, pr.phone AS seller_phone, image.image_url AS cover_image
    FROM public.products p
    LEFT JOIN public.profiles pr ON pr.id = p.seller_id
    LEFT JOIN LATERAL (
      SELECT pi.image_url
      FROM public.product_images pi
      WHERE pi.product_id = p.id
      ORDER BY pi.image_order ASC NULLS LAST
      LIMIT 1
    ) image ON true
    WHERE p.is_active = true AND p.sold = false
      AND p.whatsapp_group_posted_at IS NULL
      AND p.whatsapp_group_skipped_at IS NULL
    ORDER BY p.created_at DESC
    LIMIT 30 OFFSET (v_page * 30)
  ) q;
  RETURN jsonb_build_object('ok', true, 'listings', COALESCE(v_listings, '[]'::jsonb), 'page', v_page);
END;
$$;

CREATE OR REPLACE FUNCTION public._admin_mark_whatsapp_group_listing(p_token text, p_product_id uuid, p_action text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_auth jsonb;
  v_admin_id uuid;
BEGIN
  v_auth := public.admin_verify(p_token);
  IF COALESCE((v_auth->>'ok')::boolean, false) IS NOT TRUE THEN
    RETURN jsonb_build_object('ok', false, 'error', COALESCE(v_auth->>'error', 'Unauthorized'));
  END IF;
  v_admin_id := NULLIF(v_auth->'admin'->>'id', '')::uuid;
  IF p_action = 'posted' THEN
    UPDATE public.products SET whatsapp_group_posted_at = now()
      WHERE id = p_product_id AND whatsapp_group_posted_at IS NULL AND whatsapp_group_skipped_at IS NULL;
  ELSIF p_action = 'skipped' THEN
    UPDATE public.products SET whatsapp_group_skipped_at = now()
      WHERE id = p_product_id AND whatsapp_group_posted_at IS NULL AND whatsapp_group_skipped_at IS NULL;
  ELSE
    RETURN jsonb_build_object('ok', false, 'error', 'Invalid action');
  END IF;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Listing is missing or already processed');
  END IF;
  INSERT INTO public.audit_log (admin_id, action, target_type, target_id, details)
  VALUES (v_admin_id, 'whatsapp_group_' || p_action, 'product', p_product_id::text,
          jsonb_build_object('source', 'whatsapp_group_poster'));
  RETURN jsonb_build_object('ok', true);
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_mark_whatsapp_posted(p_token text, p_product_id uuid)
RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  SELECT public._admin_mark_whatsapp_group_listing(p_token, p_product_id, 'posted');
$$;

CREATE OR REPLACE FUNCTION public.admin_mark_whatsapp_skipped(p_token text, p_product_id uuid)
RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  SELECT public._admin_mark_whatsapp_group_listing(p_token, p_product_id, 'skipped');
$$;

REVOKE ALL ON FUNCTION public._admin_mark_whatsapp_group_listing(text, uuid, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_get_unposted_listings(text, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_mark_whatsapp_posted(text, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_mark_whatsapp_skipped(text, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_get_unposted_listings(text, integer) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_mark_whatsapp_posted(text, uuid) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_mark_whatsapp_skipped(text, uuid) TO anon, authenticated;
