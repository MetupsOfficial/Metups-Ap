# Metups

Metups is split into a Cloudflare Pages frontend, a Cloudflare Worker API, and
Supabase database assets.

## What it does

- `frontend/` — static site deployed to Cloudflare Pages (`metups.com`)
- `backend/` — WhatsApp webhook and payment API deployed to Cloudflare Workers
- `database/` — Supabase migrations, policies, and Edge Functions
- Extracts the sender phone and message body
- Parses basic buyer intent for search requests
- Queries the existing Metups Supabase products table
- Formats a concise response for WhatsApp

## Local run

```bash
cd backend
npm install
cp ../.env.example ../.env
npm start
```

## Runtime configuration

Never commit real credentials. Copy [`.env.example`](.env.example) to `.env`
for local values; Cloudflare Worker values belong in `backend/.dev.vars` locally
and in Worker secrets in production.

The frontend reads public Supabase settings from the ignored
`frontend/assets/js/runtime-config.js`. Copy
[`runtime-config.example.js`](frontend/assets/js/runtime-config.example.js) to
that filename for local development, and generate the same file from deployment
secrets during your Cloudflare Pages build. Supabase URL and anon keys are
browser-visible configuration, not private credentials; keep RLS enabled and
never expose a service-role key.

The SEO Pages Function also needs `SUPABASE_URL`, `SUPABASE_ANON_KEY`, and
`SITE_URL` (`https://metups.com`) as Cloudflare Pages environment variables in
both Production and Preview. Set the Pages project root to `frontend/` so its
`functions/` directory is discovered, with `.` as the build output directory.
The backend Worker owns `metups.com/api/payments/*`, so the support page calls
the payment endpoints on the same origin and does not need a Pages proxy or a
separate API hostname. Deploy the Worker after changing its route configuration.
The backend Worker needs the Paynow and Supabase secrets documented in
`backend/.dev.vars.example`.
Before deploying the Function, apply
[`seo_product_status_rpc.sql`](database/migrations/seo_product_status_rpc.sql)
in the Supabase SQL Editor; it exposes only active public listing projections,
facet counts, and the minimum lifecycle fields used for 410 responses.

Set Edge Function values (`RESEND_API_KEY`, `FROM_EMAIL`, `APP_URL`, and any
Twilio credentials) through Supabase Edge Function secrets.

## Health check

```bash
curl http://localhost:3000/health
```
