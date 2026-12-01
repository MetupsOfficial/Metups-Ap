-- Product-card first-contact attachments and multiple wishlist alerts.
CREATE EXTENSION IF NOT EXISTS pgcrypto;
ALTER TABLE public.messages ADD COLUMN IF NOT EXISTS attachment jsonb;

-- Only explicit Metups signup may create a profile. Supabase OAuth login can
-- create an Auth identity for an unknown Google account; leave it unprovisioned
-- so the OAuth callback can reject it and ask the user to sign up.
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF COALESCE(NEW.raw_user_meta_data->>'metups_signup', '') <> 'true' THEN
    RETURN NEW;
  END IF;
  INSERT INTO public.profiles (id, email, full_name, phone)
  VALUES (
    NEW.id,
    NEW.email,
    COALESCE(NEW.raw_user_meta_data->>'full_name', split_part(NEW.email, '@', 1)),
    NULLIF(BTRIM(NEW.raw_user_meta_data->>'phone'), '')
  )
  ON CONFLICT (id) DO NOTHING;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
CREATE TRIGGER on_auth_user_created
  AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.handle_new_user();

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

-- Keep the existing admin_sessions token store. Its profile_id identifies the
-- administrator; role and identity data remain in profiles.
ALTER TABLE public.admin_sessions ADD COLUMN IF NOT EXISTS profile_id uuid
  REFERENCES public.profiles(id) ON DELETE CASCADE;
ALTER TABLE public.admin_sessions ALTER COLUMN admin_id DROP NOT NULL;
CREATE INDEX IF NOT EXISTS admin_sessions_profile_id_idx
  ON public.admin_sessions(profile_id) WHERE profile_id IS NOT NULL;

CREATE OR REPLACE FUNCTION public._admin_check_token(p_token text)
RETURNS TABLE (admin_id uuid, admin_role smallint, admin_name text)
LANGUAGE sql SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT p.id, p.admin_role::smallint, COALESCE(p.full_name, p.email)
  FROM public.admin_sessions s
  JOIN public.profiles p ON p.id = COALESCE(s.profile_id, s.admin_id)
  WHERE s.token_hash = encode(digest(p_token, 'sha256'), 'hex')
    AND s.expires_at > now()
    AND p.admin_role IS NOT NULL;
$$;

-- Repoint legacy admin foreign keys to profile identities. The old admin_users
-- table is no longer an identity or role source; admin_sessions remains only
-- as a token store, with profile_id identifying the administrator.
DO $$
DECLARE
  v_fk record;
  v_delete_action text;
BEGIN
  FOR v_fk IN
    SELECT c.conrelid::regclass AS relation_name, c.conname,
           a.attname AS column_name, c.confdeltype
    FROM pg_constraint c
    JOIN pg_attribute a
      ON a.attrelid = c.conrelid AND a.attnum = c.conkey[1]
    WHERE c.contype = 'f'
      AND c.confrelid = 'public.admin_users'::regclass
      AND array_length(c.conkey, 1) = 1
  LOOP
    v_delete_action := CASE v_fk.confdeltype
      WHEN 'c' THEN 'CASCADE'
      WHEN 'n' THEN 'SET NULL'
      WHEN 'd' THEN 'SET DEFAULT'
      WHEN 'r' THEN 'RESTRICT'
      ELSE 'NO ACTION'
    END;
    EXECUTE format('ALTER TABLE %s DROP CONSTRAINT %I', v_fk.relation_name, v_fk.conname);
    EXECUTE format(
      'ALTER TABLE %s ADD CONSTRAINT %I FOREIGN KEY (%I) REFERENCES public.profiles(id) ON DELETE %s',
      v_fk.relation_name, v_fk.conname, v_fk.column_name, v_delete_action
    );
  END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_mint_session(p_user_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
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

-- Administrator access is managed on profile rows, never in admin_users.
CREATE OR REPLACE FUNCTION public.admin_manage_admins(
  p_token text, p_action text, p_target jsonb DEFAULT '{}'::jsonb
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_admin record;
  v_admins jsonb;
  v_profile_id uuid;
  v_role integer;
  v_email text;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND OR v_admin.admin_role IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Unauthorized');
  END IF;

  IF p_action = 'list' THEN
    SELECT jsonb_agg(row_to_json(r) ORDER BY r.role, r.created_at) INTO v_admins
    FROM (
      SELECT id, email, full_name AS name, admin_role AS role,
             NOT COALESCE(is_banned, false) AS is_active,
             to_char(last_seen_at, 'DD Mon YYYY HH24:MI') AS last_login_at,
             to_char(created_at, 'DD Mon YYYY') AS created_at
      FROM public.profiles
      WHERE admin_role IS NOT NULL
    ) r;
    RETURN jsonb_build_object('ok', true, 'admins', COALESCE(v_admins, '[]'::jsonb));
  END IF;

  IF v_admin.admin_role <> 0 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Only Super Admins can change administrator access');
  END IF;

  IF p_action = 'create' THEN
    v_email := lower(trim(COALESCE(p_target->>'email', '')));
    v_role := COALESCE(NULLIF(p_target->>'role', '')::integer, 1);
    IF v_email = '' OR v_role IS NULL OR v_role NOT BETWEEN 1 AND 3 THEN
      RETURN jsonb_build_object('ok', false, 'error', 'Provide an email and a role from 1 to 3');
    END IF;
    SELECT p.id INTO v_profile_id
    FROM public.profiles p
    JOIN auth.users u ON u.id = p.id
    WHERE lower(trim(p.email)) = v_email
      AND p.admin_role IS NULL
      AND u.email_confirmed_at IS NOT NULL
    ORDER BY p.created_at
    LIMIT 1;
    IF v_profile_id IS NULL THEN
      IF EXISTS (SELECT 1 FROM public.profiles WHERE lower(trim(email)) = v_email AND admin_role IS NOT NULL) THEN
        RETURN jsonb_build_object('ok', false, 'error', 'This Metups account already has administrator access');
      END IF;
      RETURN jsonb_build_object('ok', false, 'error', 'This person must create and verify a Metups account first');
    END IF;
    UPDATE public.profiles SET admin_role = v_role, is_admin = true WHERE id = v_profile_id;
    INSERT INTO public.audit_log (admin_id, admin_name, action, target_type, target_id, details)
    VALUES (v_admin.admin_id, v_admin.admin_name, 'grant_admin_access', 'profile', v_profile_id::text,
            jsonb_build_object('role', v_role));
    RETURN jsonb_build_object('ok', true);
  ELSIF p_action = 'update_role' THEN
    v_role := NULLIF(p_target->>'role', '')::integer;
    IF v_role IS NULL OR v_role NOT BETWEEN 1 AND 3 THEN
      RETURN jsonb_build_object('ok', false, 'error', 'Role must be between 1 and 3');
    END IF;
    UPDATE public.profiles SET admin_role = v_role, is_admin = true
      WHERE id = (p_target->>'id')::uuid AND admin_role BETWEEN 1 AND 3;
    IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'Admin profile not found'); END IF;
    INSERT INTO public.audit_log (admin_id, admin_name, action, target_type, target_id, details)
    VALUES (v_admin.admin_id, v_admin.admin_name, 'change_admin_role', 'profile', (p_target->>'id'),
            jsonb_build_object('role', v_role));
    RETURN jsonb_build_object('ok', true);
  ELSIF p_action = 'deactivate' THEN
    UPDATE public.profiles SET admin_role = NULL, is_admin = false
      WHERE id = (p_target->>'id')::uuid AND admin_role BETWEEN 1 AND 3
      RETURNING id INTO v_profile_id;
    IF v_profile_id IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'Admin profile not found'); END IF;
    DELETE FROM public.admin_sessions WHERE profile_id = v_profile_id OR admin_id = v_profile_id;
    INSERT INTO public.audit_log (admin_id, admin_name, action, target_type, target_id)
    VALUES (v_admin.admin_id, v_admin.admin_name, 'remove_admin_access', 'profile', v_profile_id::text);
    RETURN jsonb_build_object('ok', true);
  END IF;
  RETURN jsonb_build_object('ok', false, 'error', 'Unknown action');
END;
$$;
REVOKE ALL ON FUNCTION public.admin_manage_admins(text, text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_manage_admins(text, text, jsonb) TO anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_issue_session_from_account() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_login(text, text, text) FROM PUBLIC, anon, authenticated;

-- MCC administrator grants use the same profile IDs as admin_role.
CREATE OR REPLACE FUNCTION public.mcc_manage_admin_permissions(
  p_token text, p_admin_id uuid, p_permissions jsonb DEFAULT '[]'::jsonb
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_admin record; v_permission jsonb; v_department text;
BEGIN
  SELECT * INTO v_admin FROM public._admin_check_token(p_token);
  IF NOT FOUND OR v_admin.admin_role <> 0 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Only a Super Admin can assign MCC access');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.profiles WHERE id = p_admin_id AND admin_role IS NOT NULL) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Admin profile not found');
  END IF;
  DELETE FROM public.mcc_admin_permissions WHERE admin_id = p_admin_id;
  FOR v_permission IN SELECT * FROM jsonb_array_elements(COALESCE(p_permissions, '[]'::jsonb)) LOOP
    v_department := v_permission->>'department';
    IF v_department IN ('executive','marketplace','people','customer_success','growth','intelligence','knowledge','decisions','roadmap','trust_safety','finance','ai')
       AND COALESCE((v_permission->>'read')::boolean, false) THEN
      INSERT INTO public.mcc_admin_permissions
        (admin_id, department, can_read, can_create, can_update, can_delete, created_by, updated_by)
      VALUES
        (p_admin_id, v_department, true,
         COALESCE((v_permission->>'create')::boolean, false),
         COALESCE((v_permission->>'update')::boolean, false),
         COALESCE((v_permission->>'delete')::boolean, false),
         v_admin.admin_id, v_admin.admin_id);
    END IF;
  END LOOP;
  INSERT INTO public.audit_log (admin_id, admin_name, action, target_type, target_id, details)
  VALUES (v_admin.admin_id, v_admin.admin_name, 'mcc_assign_permissions', 'profile', p_admin_id::text,
          jsonb_build_object('permissions', p_permissions));
  RETURN jsonb_build_object('ok', true);
END;
$$;

-- Bootstrap the verified master account on its ordinary profile row. Direct
-- client inserts/updates cannot grant roles to other profiles.
CREATE OR REPLACE FUNCTION public.bootstrap_metups_super_admin()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_is_master boolean;
BEGIN
  v_is_master := lower(trim(COALESCE(NEW.email, ''))) = 'bhebheeugine@gmail.com'
    AND EXISTS (
      SELECT 1 FROM auth.users u
      WHERE u.id = NEW.id
        AND lower(trim(u.email)) = 'bhebheeugine@gmail.com'
        AND u.email_confirmed_at IS NOT NULL
    );

  IF v_is_master THEN
    NEW.admin_role := 0;
    NEW.is_admin := true;
  ELSIF TG_OP = 'INSERT' THEN
    NEW.admin_role := NULL;
    NEW.is_admin := false;
  ELSIF lower(trim(COALESCE(OLD.email, ''))) = 'bhebheeugine@gmail.com'
     AND OLD.admin_role = 0
     AND lower(trim(COALESCE(NEW.email, ''))) <> 'bhebheeugine@gmail.com' THEN
    NEW.admin_role := NULL;
    NEW.is_admin := false;
  ELSIF auth.uid() = NEW.id THEN
    NEW.admin_role := OLD.admin_role;
    NEW.is_admin := OLD.is_admin;
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS profiles_bootstrap_metups_super_admin ON public.profiles;
CREATE TRIGGER profiles_bootstrap_metups_super_admin
  BEFORE INSERT OR UPDATE OF email, admin_role, is_admin ON public.profiles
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
    UPDATE public.profiles SET admin_role = 0, is_admin = true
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
UPDATE public.profiles p SET admin_role = 0, is_admin = true
FROM auth.users u
WHERE u.id = p.id AND lower(trim(u.email)) = 'bhebheeugine@gmail.com'
  AND lower(trim(p.email)) = 'bhebheeugine@gmail.com'
  AND u.email_confirmed_at IS NOT NULL AND p.admin_role IS DISTINCT FROM 0;
