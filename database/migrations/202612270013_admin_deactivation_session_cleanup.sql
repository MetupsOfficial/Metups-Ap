-- Remove stored sessions as soon as an admin account is deactivated.
CREATE OR REPLACE FUNCTION public.mcc_revoke_sessions_on_admin_deactivation()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF OLD.is_active IS TRUE AND NEW.is_active IS FALSE THEN
    DELETE FROM public.admin_sessions WHERE admin_id = NEW.id;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS mcc_admin_deactivation_revoke_sessions ON public.admin_users;
CREATE TRIGGER mcc_admin_deactivation_revoke_sessions
AFTER UPDATE OF is_active ON public.admin_users
FOR EACH ROW
WHEN (OLD.is_active IS TRUE AND NEW.is_active IS FALSE)
EXECUTE FUNCTION public.mcc_revoke_sessions_on_admin_deactivation();

REVOKE ALL ON FUNCTION public.mcc_revoke_sessions_on_admin_deactivation() FROM PUBLIC, anon, authenticated;
