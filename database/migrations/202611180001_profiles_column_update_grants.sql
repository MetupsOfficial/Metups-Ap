-- Restrict authenticated profile updates to self-service fields. RLS still
-- limits the row to auth.uid(); column privileges prevent changing account
-- and system-managed state such as roles, bans, counters, and ratings.
REVOKE UPDATE ON TABLE public.profiles FROM authenticated;

GRANT UPDATE (
  email,
  full_name,
  avatar_url,
  phone,
  bio,
  location,
  city,
  country,
  country_code,
  lat,
  lng,
  notification_preferences,
  is_public,
  blocked_users
) ON TABLE public.profiles TO authenticated;
