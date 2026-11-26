# Subscription and payments implementation decisions

## Assumptions selected for this build

- **Top-up expiry:** credits expire at 23:59:59 Africa/Harare time on the Sunday at the end of the ISO calendar week after purchase. The rolling seven-day listing counter remains independent. This resolves the specification's open item A using its proposed interpretation.
- **Priority support:** added `priority_support_enabled boolean NOT NULL DEFAULT false` to `user_entitlements`. No UI, enforcement, ranking effect, or RPC behavior reads or changes it. This resolves open item B conservatively while its business meaning remains undecided.
- **Existing admin identity:** this repository stores the profile privilege as `profiles.role = 'admin'`; it has no `is_admin` field. The direct-update regression test therefore targets `role='admin'` and expects PostgreSQL `42501`.
- **Payment schema gap:** no checked-in migration defines `support_payments` or the four named support RPCs, although the support and admin pages call them. The migration renames `support_payments` if present, then creates the documented `payments` contract if neither table exists. The existing support page RPC signatures and response keys are preserved.
- **Trusted payment settlement:** entitlement grants and paid listing mutations are only executable by `service_role`. `settle_paid_payment` is the trusted settlement entry point. This prevents a signed-in client from granting itself a plan, top-up, badge, or promotion.
- **Paynow mobile checkout:** Paynow's mobile endpoint is used for EcoCash PIN prompts. The browser stays on Metups; the Worker stores the transaction, verifies provider hashes and amount/reference, polls status, and handles callbacks. The Worker expects `PAYNOW_INTEGRATION_ID`, `PAYNOW_INTEGRATION_KEY`, and a valid `PAYNOW_AUTH_EMAIL` value.
- **Promotion and verification ranking weights:** used the requested provisional values (+0.30 featured, +0.15 verified). They need tuning against real search ordering.

## Release behavior

All feature flags are inserted disabled and existing flag values are preserved on re-run. The insert trigger bypasses listing limits and price caps when their flags are disabled. Quota and perk resolution are separate: `getQuota` reads the current plan, while `getPerks` reads the highest plan rank ever reached.

## Schema validation still needed

The repository has no configured database URL or local Supabase/Postgres test harness, so SQL migrations and pgTAP tests could not be executed here. In particular, apply the migration to a disposable copy first and verify legacy `support_payments` column compatibility if that table exists in the live project. Configure Paynow credentials and settlement callbacks before enabling paid checkout.

The later schema snapshot supplied by Eugine confirms that profiles has `is_admin` (the regression test now targets that exact column) and that a `payments` table already exists with `purpose`, `metadata`, `method`, and `reference`. It also shows `admin_sessions(token_hash)`, while repository admin SQL authenticates through `admin_tokens(token)`. See [the provider architecture](docs/payment-provider-architecture.md) for the reconciled migration plan. The admin session mismatch and provider callback integration still need implementation against the live schema before the current subscription migration is safe to apply.

## Keep checkout on Metups

- Removed the support page's Paynow hosted checkout navigation, including its hard-coded fallback payment URL. That fallback was unsafe because it was not tied to the submitted amount or payment record.
- Chose Pesepay Embedded Checkout for card payments because its documented embedded flow can render in the current Metups page. Paynow's card/web flow returns a hosted URL, so it cannot satisfy the no-Paynow-redirect requirement; Paynow can remain an in-page mobile-money option only.
- Until the embedded provider endpoint and credentials are configured, the subscription RPC rejects card checkout instead of returning a redirect mode. Paynow is used for EcoCash mobile prompts only.
- Pesepay card checkout is still not live. The Paynow mobile flow uses Worker configuration and adds callback/status handling; apply the database migration and configure the Worker route before taking live requests. Details and official provider references are in [the provider architecture](docs/payment-provider-architecture.md).
- Redesigned `support.html` around only name, mobile number, and amount. The EcoCash button now starts an on-page PIN prompt through Paynow and waits for the provider result. Card payment remains disabled until Pesepay Embedded Checkout is configured. Removed email, messages, transaction-reference collection, and the misleading success screen.

## Resolve the support payment 405

- The Cloudflare event showed that `POST /api/payments/support` reached the Pages origin and received an empty 405. The configured payment Worker route had been moved to `api.metups.com`, but that hostname has no DNS record, so requests to `metups.com` could not reach the Worker.
- Route payment endpoints directly through the existing `metups.com` hostname, matching the support page's same-origin requests. The Paynow callback also uses this Worker route.
- Remove the Pages proxy and separate API-host setting; after deploying the Worker route configuration, the existing browser POST and status polling reach the Worker without an extra DNS dependency.
