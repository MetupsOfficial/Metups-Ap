import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

Deno.serve(async (request) => {
  if (request.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders });
  if (request.method !== 'POST') return reply({ error: 'Method not allowed' }, 405);

  try {
    const body = await request.json().catch(() => ({}));
    const bearerToken = request.headers.get('Authorization')?.replace(/^Bearer\s+/i, '');
    const accessToken = body.access_token || bearerToken;
    if (typeof accessToken !== 'string' || accessToken.length < 20) {
      return reply({ error: 'Invalid session' }, 400);
    }

    const url = Deno.env.get('SUPABASE_URL');
    const anonKey = Deno.env.get('SUPABASE_ANON_KEY');
    const serviceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
    if (!url || !anonKey || !serviceKey) return reply({ error: 'Server configuration error' }, 500);

    const authClient = createClient(url, anonKey, { auth: { persistSession: false } });
    const { data: { user }, error: authError } = await authClient.auth.getUser(accessToken);
    if (authError || !user) return reply({ error: 'Invalid session' }, 401);

    const admin = createClient(url, serviceKey, { auth: { persistSession: false } });
    const byId = await admin.from('profiles').select('id').eq('id', user.id).maybeSingle();
    if (byId.error) return reply({ error: 'Could not verify Metups profile' }, 500);

    let profileExists = !!byId.data;
    if (!profileExists && user.email) {
      const byEmail = await admin.from('profiles').select('id').ilike('email', user.email).maybeSingle();
      if (byEmail.error) return reply({ error: 'Could not verify Metups profile' }, 500);
      profileExists = !!byEmail.data;
    }
    if (profileExists) return reply({ error: 'Account has a Metups profile' }, 409);

    const { error: deleteError } = await admin.auth.admin.deleteUser(user.id);
    if (deleteError) return reply({ error: 'Could not remove unprovisioned account' }, 500);
    return reply({ ok: true });
  } catch {
    return reply({ error: 'Invalid request' }, 400);
  }
});

function reply(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, 'Content-Type': 'application/json' },
  });
}
