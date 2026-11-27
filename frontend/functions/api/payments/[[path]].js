const DEFAULT_PAYMENTS_API = 'https://whatsapp.metups.com';

export async function onRequest(context) {
  const incoming = new URL(context.request.url);
  let api;
  try {
    api = new URL(context.env.PAYMENTS_API_URL || DEFAULT_PAYMENTS_API);
  } catch {
    return Response.json({ error: 'Payment service is unavailable.' }, { status: 502 });
  }
  if (api.protocol !== 'https:') return Response.json({ error: 'Payment service is unavailable.' }, { status: 502 });

  const path = incoming.pathname;
  const allowed = path === '/api/payments/support'
    || path === '/api/payments/checkout'
    || /^\/api\/payments\/(?:support|checkout)\/[0-9a-f-]{36}$/i.test(path)
    || path === '/api/payments/paynow/callback';
  if (!allowed) return new Response('Not found', { status: 404 });

  api.pathname = path;
  api.search = incoming.search;
  const headers = new Headers(context.request.headers);
  headers.delete('host');
  headers.delete('content-length');
  try {
    return await fetch(new Request(api, {
      method: context.request.method,
      headers,
      body: ['GET', 'HEAD'].includes(context.request.method) ? undefined : context.request.body,
      redirect: 'manual',
    }));
  } catch (error) {
    console.error('Payments API proxy failed', { path, message: error?.message });
    return Response.json({ error: 'Payments are temporarily unavailable. Please try again shortly.' }, {
      status: 502, headers: { 'cache-control': 'no-store' },
    });
  }
}
