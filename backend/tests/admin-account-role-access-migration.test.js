import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';

test('admin roles stay server-managed and normal Metups sessions mint dashboard tokens', async () => {
  const sql = await readFile(new URL('../../database/migrations/202612010001_first_contact_wishlist_admin_roles.sql', import.meta.url), 'utf8');

  assert.match(sql, /ADD COLUMN IF NOT EXISTS admin_role integer/i);
  assert.match(sql, /admin_role BETWEEN 0 AND 3/i);
  assert.match(sql, /REVOKE UPDATE ON TABLE public\.profiles FROM authenticated/i);
  assert.match(sql, /admin_mint_session\(p_user_id uuid\)/i);
  assert.match(sql, /auth\.uid\(\) IS DISTINCT FROM p_user_id/i);
  assert.match(sql, /profile_id, token_hash/i);
  assert.match(sql, /bootstrap_metups_super_admin/i);
  assert.match(sql, /INSERT INTO public\.profiles \(id, email, full_name\)/i);
  assert.match(sql, /email_confirmed_at IS NOT NULL/i);
  assert.doesNotMatch(sql, /GRANT UPDATE \([^)]*admin_role/is);
});
