-- Remove stored sessions as soon as an admin account is deactivated.
CREATE OR REPLACE FUNCTION public.mcc_revoke_sessions_on_admin_deactivation()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF (OLD.admin_role IS NOT NULL AND NEW.admin_role IS NULL)
     OR (OLD.admin_role IS NOT NULL AND NOT COALESCE(OLD.is_banned, false)
         AND COALESCE(NEW.is_banned, false)) THEN
    DELETE FROM public.admin_sessions
    WHERE profile_id = NEW.id OR admin_id = NEW.id;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS mcc_admin_deactivation_revoke_sessions ON public.admin_users;
DROP TRIGGER IF EXISTS mcc_admin_deactivation_revoke_sessions ON public.profiles;
CREATE TRIGGER mcc_admin_deactivation_revoke_sessions
AFTER UPDATE OF admin_role, is_banned ON public.profiles
FOR EACH ROW
WHEN ((OLD.admin_role IS NOT NULL AND NEW.admin_role IS NULL)
   OR (OLD.admin_role IS NOT NULL AND NOT COALESCE(OLD.is_banned, false)
       AND COALESCE(NEW.is_banned, false)))
EXECUTE FUNCTION public.mcc_revoke_sessions_on_admin_deactivation();

REVOKE ALL ON FUNCTION public.mcc_revoke_sessions_on_admin_deactivation() FROM PUBLIC, anon, authenticated;
