-- The validation trigger must be able to read the canonical type even when
-- product_item_types has RLS enabled. Active taxonomy rows are also safe for
-- clients to read when populating category controls.
ALTER TABLE public.product_item_types ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS product_item_types_read_active
  ON public.product_item_types;
CREATE POLICY product_item_types_read_active
  ON public.product_item_types
  FOR SELECT
  TO anon, authenticated
  USING (is_active = true);

GRANT SELECT ON public.product_item_types TO anon, authenticated;

-- SECURITY DEFINER makes the integrity check independent of the caller's
-- row-level visibility. The explicit schema qualification and fixed search
-- path keep the lookup deterministic.
CREATE OR REPLACE FUNCTION public.enforce_product_item_type_category()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  expected_category text;
BEGIN
  SELECT t.category INTO expected_category
  FROM public.product_item_types AS t
  WHERE t.slug = NEW.item_type
    AND t.is_active = true;

  IF expected_category IS NULL THEN
    RAISE EXCEPTION 'Unknown or inactive product item type: %', NEW.item_type;
  END IF;
  IF NEW.category IS DISTINCT FROM expected_category THEN
    RAISE EXCEPTION 'Product category % does not match item type %', NEW.category, NEW.item_type;
  END IF;
  RETURN NEW;
END;
$$;
