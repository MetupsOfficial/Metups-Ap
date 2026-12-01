-- Product-card first-contact attachments and multiple wishlist alerts.
ALTER TABLE public.messages ADD COLUMN IF NOT EXISTS attachment jsonb;

ALTER TABLE public.wishlists DROP CONSTRAINT IF EXISTS wishlists_unique_save;
DROP INDEX IF EXISTS public.wishlists_unique_saved_product;
CREATE UNIQUE INDEX wishlists_unique_saved_product
  ON public.wishlists(user_id, product_id) WHERE product_id IS NOT NULL;

ALTER TABLE public.wishlists ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "wishlists_own" ON public.wishlists;
DROP POLICY IF EXISTS "wishlists_own_all" ON public.wishlists;
DROP POLICY IF EXISTS wishlists_owner_rows ON public.wishlists;
CREATE POLICY wishlists_owner_rows ON public.wishlists
  FOR ALL TO authenticated
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id);
GRANT SELECT, INSERT, UPDATE, DELETE ON public.wishlists TO authenticated;

-- Admin roles are written only by trusted database functions.
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS admin_role integer;
ALTER TABLE public.profiles DROP CONSTRAINT IF EXISTS profiles_admin_role_check;
ALTER TABLE public.profiles ADD CONSTRAINT profiles_admin_role_check
  CHECK (admin_role IS NULL OR admin_role BETWEEN 0 AND 3);

-- The existing update column grant deliberately excludes admin_role. Reassert
-- the established self-service field allowlist after adding the new column.
REVOKE UPDATE ON TABLE public.profiles FROM authenticated;
GRANT UPDATE (
  email, full_name, avatar_url, phone, bio, location, city, country,
  country_code, lat, lng, notification_preferences, is_public, blocked_users
) ON TABLE public.profiles TO authenticated;

-- Keep the existing admin_sessions table and token hash format. New sessions
-- may be tied directly to a profile without creating an admin_users row.
ALTER TABLE public.admin_sessions ADD COLUMN IF NOT EXISTS profile_id uuid
  REFERENCES public.profiles(id) ON DELETE CASCADE;
ALTER TABLE public.admin_sessions ALTER COLUMN admin_id DROP NOT NULL;
CREATE INDEX IF NOT EXISTS admin_sessions_profile_id_idx
  ON public.admin_sessions(profile_id) WHERE profile_id IS NOT NULL;

CREATE OR REPLACE FUNCTION public._admin_check_token(p_token text)
RETURNS TABLE (admin_id uuid, admin_role smallint, admin_name text)
LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  SELECT s.admin_id,
         COALESCE(au.role::integer, p.admin_role)::smallint,
         COALESCE(au.name, p.full_name, p.email)
  FROM public.admin_sessions s
  LEFT JOIN public.admin_users au ON au.id = s.admin_id AND au.is_active = true
  LEFT JOIN public.profiles p ON p.id = s.profile_id
  WHERE s.token_hash = encode(digest(p_token, 'sha256'), 'hex')
    AND s.expires_at > now()
    AND (au.id IS NOT NULL OR p.admin_role IS NOT NULL);
$$;

CREATE OR REPLACE FUNCTION public.admin_mint_session(p_user_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_profile public.profiles%ROWTYPE;
  v_token text;
BEGIN
  IF auth.uid() IS NULL OR auth.uid() IS DISTINCT FROM p_user_id THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Sign in to your Metups account first');
  END IF;
  SELECT * INTO v_profile FROM public.profiles WHERE id = p_user_id;
  IF NOT FOUND OR v_profile.admin_role IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'This account does not have administrator access');
  END IF;

  v_token := encode(gen_random_bytes(32), 'hex');
  INSERT INTO public.admin_sessions (id, admin_id, profile_id, token_hash, expires_at, created_at)
  VALUES (gen_random_uuid(), NULL, v_profile.id,
          encode(digest(v_token, 'sha256'), 'hex'),
          now() + interval '8 hours', now());

  RETURN jsonb_build_object(
    'ok', true,
    'token', v_token,
    'admin', jsonb_build_object(
      'id', v_profile.id,
      'name', COALESCE(v_profile.full_name, v_profile.email),
      'role', v_profile.admin_role,
      'email', v_profile.email
    )
  );
END;
$$;
REVOKE ALL ON FUNCTION public.admin_mint_session(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_mint_session(uuid) TO authenticated;

-- Bootstrap only when Eugine creates the ordinary Metups profile. This does
-- not create a legacy admin_users record or expose a client-writable role.
CREATE OR REPLACE FUNCTION public.bootstrap_metups_super_admin()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF lower(trim(NEW.email)) = 'bhebheeugine@gmail.com'
     AND EXISTS (
       SELECT 1 FROM auth.users u
       WHERE u.id = NEW.id
         AND lower(trim(u.email)) = 'bhebheeugine@gmail.com'
         AND u.email_confirmed_at IS NOT NULL
     ) THEN
    NEW.admin_role := 0;
  ELSIF TG_OP = 'UPDATE' AND lower(trim(OLD.email)) = 'bhebheeugine@gmail.com'
     AND OLD.admin_role = 0 THEN
    NEW.admin_role := NULL;
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS profiles_bootstrap_metups_super_admin ON public.profiles;
CREATE TRIGGER profiles_bootstrap_metups_super_admin
  BEFORE INSERT OR UPDATE OF email ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.bootstrap_metups_super_admin();

-- Reconcile a verified master Auth account whose signup trigger did not leave
-- a profile. This uses the same identity and basic profile fields as the normal
-- handle_new_user trigger; the profile trigger above assigns the trusted role.
INSERT INTO public.profiles (id, email, full_name)
SELECT u.id, u.email,
       COALESCE(u.raw_user_meta_data->>'full_name', split_part(u.email, '@', 1))
FROM auth.users u
WHERE lower(trim(u.email)) = 'bhebheeugine@gmail.com'
  AND u.email_confirmed_at IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM public.profiles p WHERE p.id = u.id)
ON CONFLICT (id) DO NOTHING;

CREATE OR REPLACE FUNCTION public.bootstrap_metups_super_admin_after_confirmation()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF lower(trim(NEW.email)) = 'bhebheeugine@gmail.com' AND NEW.email_confirmed_at IS NOT NULL THEN
    UPDATE public.profiles SET admin_role = 0
    WHERE id = NEW.id AND lower(trim(email)) = 'bhebheeugine@gmail.com'
      AND admin_role IS DISTINCT FROM 0;
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS auth_bootstrap_metups_super_admin ON auth.users;
CREATE TRIGGER auth_bootstrap_metups_super_admin
  AFTER INSERT OR UPDATE OF email, email_confirmed_at ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.bootstrap_metups_super_admin_after_confirmation();
UPDATE public.profiles p SET admin_role = 0
FROM auth.users u
WHERE u.id = p.id AND lower(trim(u.email)) = 'bhebheeugine@gmail.com'
  AND lower(trim(p.email)) = 'bhebheeugine@gmail.com'
  AND u.email_confirmed_at IS NOT NULL AND p.admin_role IS DISTINCT FROM 0;
