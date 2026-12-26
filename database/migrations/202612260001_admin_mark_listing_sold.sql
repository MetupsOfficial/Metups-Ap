-- Let dashboard admins record a completed sale while keeping marketplace
-- state and analytics aligned with seller-initiated sold listings.
CREATE OR REPLACE FUNCTION public.admin_mark_listing_sold(
  p_token text,
  p_listing_id uuid
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record;
  v_product public.products%ROWTYPE;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'error','Unauthorized'); END IF;

  SELECT * INTO v_product FROM public.products WHERE id=p_listing_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'error','Listing not found'); END IF;
  IF v_product.sold THEN RETURN jsonb_build_object('ok',true,'already_sold',true); END IF;

  UPDATE public.products
  SET sold=true,
      sold_at=COALESCE(sold_at,now()),
      sold_price=COALESCE(sold_price,price),
      updated_at=now()
  WHERE id=p_listing_id;

  INSERT INTO public.audit_log(admin_id,admin_name,action,target_type,target_id,details)
  VALUES(v_admin.admin_id,v_admin.admin_name,'mark_listing_sold','listing',p_listing_id::text,
    jsonb_build_object('title',v_product.title,'price',v_product.price));
  RETURN jsonb_build_object('ok',true);
END;
$$;

REVOKE ALL ON FUNCTION public.admin_mark_listing_sold(text,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_mark_listing_sold(text,uuid) TO anon, authenticated;
