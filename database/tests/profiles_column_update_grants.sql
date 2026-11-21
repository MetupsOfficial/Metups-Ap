-- Run against a Supabase test database with pgTAP installed and at least one
-- profile. Confirms the authenticated role cannot target a privileged column.
BEGIN;

SELECT plan(2);

SELECT ok(
  EXISTS (SELECT 1 FROM public.profiles),
  'test fixture has an existing profile'
);

SELECT set_config(
  'request.jwt.claim.sub',
  (SELECT id::text FROM public.profiles ORDER BY id LIMIT 1),
  true
);
SELECT set_config(
  'metups.test.user_id',
  (SELECT id::text FROM public.profiles ORDER BY id LIMIT 1),
  true
);
SET LOCAL ROLE authenticated;

SELECT throws_ok(
  format(
    'UPDATE public.profiles SET role = %L WHERE id = %L::uuid',
    'admin',
    current_setting('metups.test.user_id')
  ),
  '42501',
  NULL,
  'authenticated self-update targeting the admin role is rejected'
);

RESET ROLE;
SELECT * FROM finish();
ROLLBACK;
