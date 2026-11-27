import { createSupabaseClient } from './supabase';

type PaymentRow = {
  id: string;
  reference: string;
  amount: number;
  phone: string;
  status: string;
  provider_poll_url: string | null;
  provider_status: string | null;
  purpose?: string;
  user_id?: string | null;
  metadata?: Record<string, unknown>;
};

type Env = {
  SUPABASE_URL: string;
  SUPABASE_SECRET_KEY: string;
  PAYNOW_INTEGRATION_ID?: string;
  PAYNOW_INTEGRATION_KEY?: string;
  PAYNOW_AUTH_EMAIL?: string;
  METUPS_PUBLIC_URL?: string;
};

const PAYNOW_MOBILE_URL = 'https://www.paynow.co.zw/interface/remotetransaction';

export async function createSupportPayment(request: Request, env: Env): Promise<Response> {
  if (!env.PAYNOW_INTEGRATION_ID || !env.PAYNOW_INTEGRATION_KEY || !env.PAYNOW_AUTH_EMAIL) {
    return json({ error: 'Paynow mobile checkout needs its integration ID, key, and account email configured on the Worker.' }, 503);
  }

  let body: Record<string, unknown>;
  try {
    const parsed: unknown = await request.json();
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return json({ error: 'Invalid request.' }, 400);
    body = parsed as Record<string, unknown>;
  } catch {
    return json({ error: 'Invalid request.' }, 400);
  }

  const name = typeof body.name === 'string' ? body.name.trim().slice(0, 100) : '';
  const phone = normalizeEcoCashPhone(body.phone);
  const parsedAmount = Number(body.amount);
  const amount = Number.isFinite(parsedAmount) ? Math.round(parsedAmount * 100) / 100 : Number.NaN;
  if (!name) return json({ error: 'Enter your name.' }, 400);
  if (!phone) return json({ error: 'Enter a valid EcoCash number starting with 077 or 078.' }, 400);
  if (!Number.isFinite(amount) || amount < 0.5 || amount > 10000) return json({ error: 'Enter an amount between $0.50 and $10,000.' }, 400);

  const supabase = createAdminClient(env);
  const phoneHash = await hmacPhone(phone, env.PAYNOW_INTEGRATION_KEY!);
  const { data: rateLimit, error: rateLimitError } = await supabase.rpc('reserve_support_payment_request', { p_phone_hash: phoneHash });
  if (rateLimitError || !rateLimit || typeof rateLimit.allowed !== 'boolean') {
    return json({ error: 'Payment requests are temporarily unavailable. Please try again shortly.' }, 503);
  }
  if (!rateLimit.allowed) return json({ error: 'Please wait 15 minutes before requesting another EcoCash prompt for this number.' }, 429);

  const { data: existing, error: existingError } = await supabase
    .from('payments')
    .select('id')
    .eq('phone', phone)
    .eq('purpose', 'support_tip')
    .eq('status', 'pending')
    .eq('provider', 'paynow')
    .in('provider_status', ['Ok', 'initiating', 'initiation_uncertain'])
    .limit(1);
  if (existingError) return json({ error: 'Could not check for an existing payment request.' }, 502);
  if (existing?.length) return json({ error: 'There is already a payment request waiting for this number. Check your phone or wait for it to expire.' }, 409);

  const id = crypto.randomUUID();
  const merchantReference = `SUP-${id}`;
  const publicUrl = (env.METUPS_PUBLIC_URL || 'https://metups.com').replace(/\/+$/, '');
  const callbackUrl = `${publicUrl}/api/payments/paynow/callback`;
  const returnUrl = `${publicUrl}/features/payments/checkout.html?purpose=support_tip&payment_id=${encodeURIComponent(id)}`;
  const { data: row, error: insertError } = await supabase.from('payments').insert({
    id,
    name,
    phone,
    amount,
    currency: 'USD',
    payment_method: 'ecocash',
    method: 'ecocash',
    purpose: 'support_tip',
    metadata: {},
    status: 'pending',
    created_at: new Date().toISOString(),
    reference: merchantReference,
    provider: 'paynow',
    provider_status: 'initiating',
  }).select('id,reference,amount,phone,status').single();

  if (insertError || !row) return json({ error: 'Could not create the payment request.' }, 502);

  try {
    const response = await initiatePaynowMobile({
      integrationId: env.PAYNOW_INTEGRATION_ID,
      integrationKey: env.PAYNOW_INTEGRATION_KEY,
      authEmail: env.PAYNOW_AUTH_EMAIL,
      reference: merchantReference,
      amount,
      phone,
      additionalInfo: 'Metups support',
      resultUrl: callbackUrl,
      returnUrl,
    });

    await supabase.from('payments').update({
      provider_status: response.status || 'pending',
      provider_reference: response.paynowreference || null,
      provider_poll_url: response.pollurl,
      reference_number: response.paynowreference || null,
      paynow_poll_url: response.pollurl,
    }).eq('id', id).eq('status', 'pending');

    return json({
      ok: true,
      paymentId: id,
      instructions: response.instructions || 'Check your phone and enter your EcoCash PIN to approve the payment.',
      status: normalizePaynowStatus(response.status),
    });
  } catch (error) {
    if (error instanceof PaynowRejectedError) {
      await supabase.from('payments').update({ status: 'rejected', provider_status: 'initiation_failed' }).eq('id', id);
    } else {
      await supabase.from('payments').update({ provider_status: 'initiation_uncertain' }).eq('id', id);
      return json({
        ok: true,
        paymentId: id,
        instructions: 'We could not confirm the request response. Check your phone for an EcoCash PIN prompt before requesting another payment.',
        status: 'pending',
      });
    }
    const message = error instanceof Error ? error.message : 'Paynow could not start the mobile payment.';
    return json({ error: message }, 502);
  }
}

export async function getSupportPaymentStatus(paymentId: string, env: Env): Promise<Response> {
  if (!/^[0-9a-f-]{36}$/i.test(paymentId)) return json({ error: 'Payment request not found.' }, 404);
  if (!env.PAYNOW_INTEGRATION_KEY) return json({ error: 'Mobile payments are not configured yet.' }, 503);
  const supabase = createAdminClient(env);
  const { data: row, error } = await supabase.from('payments')
    .select('id,reference,amount,phone,status,provider_poll_url,provider_status')
    .eq('id', paymentId).eq('purpose', 'support_tip').maybeSingle() as { data: PaymentRow | null; error: unknown };
  if (error || !row) return json({ error: 'Payment request not found.' }, 404);

  if (row.status === 'pending' && row.provider_poll_url) {
    try {
      const result = await pollPaynow(row.provider_poll_url, env.PAYNOW_INTEGRATION_KEY);
      if (result.reference !== row.reference || toCents(result.amount) !== toCents(row.amount)) {
        return json({ error: 'Payment status could not be verified.' }, 502);
      }
      await updateFromPaynow(supabase, row, result.status, result.paynowreference);
      const finalStatus = normalizePaynowStatus(result.status);
      return json({ ok: true, status: finalStatus, amount: row.amount });
    } catch {
      // A temporary poll error must not be treated as a failed payment.
    }
  }

  return json({ ok: true, amount: row.amount, status: row.status === 'verified' ? 'paid' : row.status === 'rejected' ? 'failed' : 'pending' });
}

export async function initiatePaidPaymentPrompt(request: Request, env: Env): Promise<Response> {
  if (!env.PAYNOW_INTEGRATION_ID || !env.PAYNOW_INTEGRATION_KEY || !env.PAYNOW_AUTH_EMAIL) {
    return json({ error: 'Paynow mobile checkout is not configured.' }, 503);
  }
  const token = request.headers.get('authorization')?.replace(/^Bearer\s+/i, '') || '';
  if (!token) return json({ error: 'Sign in to continue.' }, 401);
  let input: Record<string, unknown>;
  try {
    const parsed: unknown = await request.json();
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return json({ error: 'Invalid request.' }, 400);
    input = parsed as Record<string, unknown>;
  } catch { return json({ error: 'Invalid request.' }, 400); }

  const paymentId = typeof input.paymentId === 'string' ? input.paymentId : '';
  const phone = normalizeEcoCashPhone(input.phone);
  if (!/^[0-9a-f-]{36}$/i.test(paymentId)) return json({ error: 'Payment was not found.' }, 404);
  if (!phone) return json({ error: 'Enter a valid EcoCash number starting with 077 or 078.' }, 400);
  const timezone = validTimezone(input.timezone);
  const supabase = createAdminClient(env);
  const { data: authData, error: authError } = await supabase.auth.getUser(token);
  if (authError || !authData.user) return json({ error: 'Your session expired. Sign in again.' }, 401);

  const { data: row, error } = await supabase.from('payments')
    .select('id,user_id,name,amount,reference,status,purpose,metadata,provider,provider_status')
    .eq('id', paymentId).eq('user_id', authData.user.id).maybeSingle();
  if (error || !row) return json({ error: 'Payment was not found.' }, 404);
  if (row.status !== 'pending') return json({ error: 'This payment is no longer pending.' }, 409);
  if (row.provider === 'paynow' && row.provider_status !== 'initiation_failed') {
    return json({ error: 'A Paynow request has already been started for this purchase.' }, 409);
  }
  if (!['plan_purchase','extra_listings','verified_badge','featured_listing'].includes(row.purpose)) {
    return json({ error: 'Unsupported payment purpose.' }, 400);
  }

  const reference = row.reference || `MET-${paymentId}`;
  const meta = { ...(row.metadata || {}), timezone };
  const { data: claimed, error: reserveError } = await supabase.from('payments').update({
    name: row.name || authData.user.user_metadata?.full_name || authData.user.email || 'Metups seller',
    phone, reference, provider: 'paynow', provider_status: 'initiating', metadata: meta,
  }).eq('id', paymentId).eq('user_id', authData.user.id).eq('status', 'pending').is('provider', null).select('id').maybeSingle();
  if (reserveError) return json({ error: 'Could not prepare this payment.' }, 502);
  if (!claimed) return json({ error: 'A payment prompt has already been started for this purchase.' }, 409);

  return startPaynowPrompt({ id: row.id, reference, amount: Number(row.amount), phone,
    purpose: row.purpose, name: row.name || 'Metups seller' }, env, supabase, input.embedded === true);
}

export async function getPaidPaymentStatus(paymentId: string, request: Request, env: Env): Promise<Response> {
  if (!/^[0-9a-f-]{36}$/i.test(paymentId)) return json({ error: 'Payment not found.' }, 404);
  const token = request.headers.get('authorization')?.replace(/^Bearer\s+/i, '') || '';
  if (!token) return json({ error: 'Sign in to continue.' }, 401);
  const supabase = createAdminClient(env);
  const { data: authData, error: authError } = await supabase.auth.getUser(token);
  if (authError || !authData.user) return json({ error: 'Your session expired. Sign in again.' }, 401);
  const { data: row, error } = await supabase.from('payments')
    .select('id,user_id,reference,amount,phone,status,purpose,metadata,provider_poll_url,provider_status')
    .eq('id', paymentId).eq('user_id', authData.user.id).maybeSingle() as { data: PaymentRow | null; error: unknown };
  if (error || !row || row.purpose === 'support_tip') return json({ error: 'Payment not found.' }, 404);
  if (row.status === 'pending' && row.provider_poll_url && env.PAYNOW_INTEGRATION_KEY) {
    try {
      const result = await pollPaynow(row.provider_poll_url, env.PAYNOW_INTEGRATION_KEY);
      if (result.reference !== row.reference || toCents(result.amount) !== toCents(row.amount)) {
        return json({ error: 'Payment status could not be verified.' }, 502);
      }
      await updateFromPaynow(supabase, row, result.status, result.paynowreference);
      const refreshed = await supabase.from('payments').select('status,metadata').eq('id', paymentId).maybeSingle();
      row.status = refreshed.data?.status || row.status;
      row.metadata = refreshed.data?.metadata || row.metadata;
    } catch { /* Temporary poll failures leave the payment pending. */ }
  }
  return json({ ok: true, status: row.status === 'verified' ? 'paid' : row.status === 'rejected' ? 'failed' : 'pending',
    payment: { id: row.id, purpose: row.purpose, amount: row.amount, metadata: row.metadata || {}, provider_status: row.provider_status } });
}

async function startPaynowPrompt(row: { id: string; reference: string; amount: number; phone: string; purpose: string; name: string }, env: Env, supabase: any, embedded = false): Promise<Response> {
  const publicUrl = (env.METUPS_PUBLIC_URL || 'https://metups.com').replace(/\/+$/, '');
  try {
    const result = await initiatePaynowMobile({
      integrationId: env.PAYNOW_INTEGRATION_ID!, integrationKey: env.PAYNOW_INTEGRATION_KEY!,
      authEmail: env.PAYNOW_AUTH_EMAIL!, reference: row.reference, amount: row.amount,
      phone: row.phone, additionalInfo: `Metups ${row.purpose.replace(/_/g, ' ')}`,
      resultUrl: `${publicUrl}/api/payments/paynow/callback`,
      returnUrl: `${publicUrl}/features/payments/checkout.html?payment_id=${encodeURIComponent(row.id)}${embedded ? '&embedded=1' : ''}`,
    });
    await supabase.from('payments').update({ provider_status: result.status || 'pending',
      provider_reference: result.paynowreference || null, provider_poll_url: result.pollurl,
      reference_number: result.paynowreference || null, paynow_poll_url: result.pollurl }).eq('id', row.id).eq('status','pending');
    return json({ ok: true, paymentId: row.id,
      instructions: result.instructions || 'Check your phone and enter your EcoCash PIN to approve the payment.',
      status: normalizePaynowStatus(result.status) });
  } catch (error) {
    if (error instanceof PaynowRejectedError) {
      await supabase.from('payments').update({ status: 'rejected', provider_status: 'initiation_failed' }).eq('id', row.id);
      return json({ error: error.message }, 502);
    }
    await supabase.from('payments').update({ provider_status: 'initiation_uncertain' }).eq('id', row.id);
    return json({ ok: true, paymentId: row.id,
      instructions: 'Check your phone for the EcoCash PIN prompt before trying again.', status: 'pending' });
  }
}

export async function handlePaynowCallback(request: Request, env: Env): Promise<Response> {
  if (!env.PAYNOW_INTEGRATION_KEY) return new Response('Unavailable', { status: 503 });
  const raw = await request.text();
  const values = new URLSearchParams(raw);
  if (!await verifyPaynowHash(values, env.PAYNOW_INTEGRATION_KEY)) return new Response('Invalid hash', { status: 400 });

  const reference = values.get('reference') || '';
  const amount = Number(values.get('amount'));
  if (!reference || !Number.isFinite(amount)) return new Response('Invalid payment data', { status: 400 });
  const supabase = createAdminClient(env);
  const { data: row, error } = await supabase.from('payments')
    .select('id,reference,amount,phone,status,purpose,provider_poll_url,provider_status')
    .eq('reference', reference).maybeSingle() as { data: PaymentRow | null; error: unknown };
  if (error || !row || toCents(row.amount) !== toCents(amount)) return new Response('Payment not found', { status: 404 });

  await updateFromPaynow(supabase, row, values.get('status') || '', values.get('paynowreference'));
  return new Response('OK', { status: 200, headers: { 'content-type': 'text/plain; charset=utf-8' } });
}

async function initiatePaynowMobile(input: {
  integrationId: string;
  integrationKey: string;
  authEmail: string;
  reference: string;
  amount: number;
  phone: string;
  additionalInfo: string;
  resultUrl: string;
  returnUrl: string;
}): Promise<Record<string, string>> {
  // Keep the exact field order used by Paynow's official Node SDK. Hash raw
  // values, then form-encode the request body.
  const fields: Record<string, string> = {
    resulturl: input.resultUrl,
    returnurl: input.returnUrl,
    reference: input.reference,
    amount: input.amount.toFixed(2),
    id: input.integrationId,
    additionalinfo: input.additionalInfo,
    authemail: input.authEmail,
    phone: input.phone,
    method: 'ecocash',
    status: 'Message',
  };
  fields.hash = await paynowHash(Object.values(fields).join('') + input.integrationKey.toLowerCase());
  const response = await fetch(PAYNOW_MOBILE_URL, {
    method: 'POST',
    headers: { 'content-type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams(fields),
    signal: AbortSignal.timeout(15000),
  });
  const responseBody = await response.text();
  const parsed = new URLSearchParams(responseBody);
  if (!response.ok || (parsed.get('status') || '').toLowerCase() !== 'ok') {
    throw new PaynowRejectedError(parsed.get('error') || 'Paynow could not send the EcoCash prompt. Check the number and Paynow integration settings.');
  }
  if (!await verifyPaynowHash(parsed, input.integrationKey)) throw new Error('Paynow response verification failed.');
  if (parsed.get('reference') !== input.reference || toCents(parsed.get('amount')) !== toCents(input.amount)) {
    throw new Error('Paynow returned a response for a different payment.');
  }
  const pollUrl = parsed.get('pollurl') || '';
  validatePollUrl(pollUrl);
  return Object.fromEntries(parsed.entries());
}

async function pollPaynow(pollUrl: string, integrationKey: string): Promise<Record<string, string>> {
  validatePollUrl(pollUrl);
  const response = await fetch(pollUrl, { method: 'POST', signal: AbortSignal.timeout(10000) });
  if (!response.ok) throw new Error('Paynow status check failed.');
  const parsed = new URLSearchParams(await response.text());
  if (!await verifyPaynowHash(parsed, integrationKey)) throw new Error('Paynow status hash was invalid.');
  return Object.fromEntries(parsed.entries());
}

function validatePollUrl(value: string): void {
  const url = new URL(value);
  if (url.protocol !== 'https:' || !/(^|\.)paynow\.co\.zw$/i.test(url.hostname)) throw new Error('Paynow returned an invalid status URL.');
}

async function verifyPaynowHash(values: URLSearchParams, integrationKey: string): Promise<boolean> {
  const supplied = values.get('hash') || '';
  if (!/^[a-f0-9]{128}$/i.test(supplied)) return false;
  const rawValues: string[] = [];
  for (const [key, value] of values.entries()) if (key.toLowerCase() !== 'hash') rawValues.push(value);
  const expected = await paynowHash(rawValues.join('') + integrationKey.toLowerCase());
  return constantTimeEqual(expected, supplied.toUpperCase());
}

async function paynowHash(value: string): Promise<string> {
  const digest = await crypto.subtle.digest('SHA-512', new TextEncoder().encode(value));
  return [...new Uint8Array(digest)].map(byte => byte.toString(16).padStart(2, '0')).join('').toUpperCase();
}

async function hmacPhone(phone: string, secret: string): Promise<string> {
  const key = await crypto.subtle.importKey('raw', new TextEncoder().encode(secret), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  const digest = await crypto.subtle.sign('HMAC', key, new TextEncoder().encode(phone));
  return [...new Uint8Array(digest)].map(byte => byte.toString(16).padStart(2, '0')).join('');
}

async function updateFromPaynow(supabase: any, row: PaymentRow, providerStatus: string, providerReference?: string | null): Promise<void> {
  const normalized = providerStatus.trim().toLowerCase();
  const status = normalized === 'paid' ? 'verified' : ['cancelled', 'canceled', 'failed', 'refunded'].includes(normalized) ? 'rejected' : 'pending';
  if (status === 'verified' && row.purpose && row.purpose !== 'support_tip') {
    const { data, error } = await supabase.rpc('settle_paid_payment', {
      p_payment_id: row.id, p_reference: providerReference || row.reference,
    });
    if (error || !data?.ok) throw new Error(data?.error || 'Could not apply the paid purchase.');
    await supabase.from('payments').update({ provider_status: providerStatus,
      provider_reference: providerReference || null, reference_number: providerReference || null,
      paynow_poll_url: row.provider_poll_url }).eq('id', row.id);
    return;
  }
  const { error } = await supabase.from('payments').update({
    status,
    provider_status: providerStatus,
    provider_reference: providerReference || undefined,
    reference_number: providerReference || undefined,
    ...(status === 'verified' ? { verified_at: new Date().toISOString() } : {}),
  }).eq('id', row.id).eq('status', 'pending');
  if (error) throw new Error('Could not save Paynow payment status.');
}

function normalizePaynowStatus(value?: string): 'pending' | 'paid' | 'failed' {
  const status = (value || '').trim().toLowerCase();
  if (status === 'paid') return 'paid';
  if (['cancelled', 'canceled', 'failed', 'refunded'].includes(status)) return 'failed';
  return 'pending';
}

function toCents(value: unknown): number {
  return Math.round(Number(value) * 100);
}

function normalizeEcoCashPhone(value: unknown): string | null {
  if (typeof value !== 'string') return null;
  let digits = value.replace(/\D/g, '');
  if (digits.startsWith('263')) digits = `0${digits.slice(3)}`;
  return /^07[78]\d{7}$/.test(digits) ? digits : null;
}

function validTimezone(value: unknown): string {
  if (typeof value !== 'string' || value.length > 80) return 'UTC';
  try { new Intl.DateTimeFormat('en', { timeZone: value }); return value; } catch { return 'UTC'; }
}

function createAdminClient(env: Env): any {
  return createSupabaseClient(env);
}

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' } });
}

function constantTimeEqual(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let difference = 0;
  for (let index = 0; index < a.length; index += 1) difference |= a.charCodeAt(index) ^ b.charCodeAt(index);
  return difference === 0;
}

class PaynowRejectedError extends Error {}
