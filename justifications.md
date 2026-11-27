# Subscription and payments implementation decisions

## Assumptions selected for this build

- **Top-up expiry:** credits expire at the same local date and time seven calendar days after payment confirmation, using the buyer's IANA time zone. The absolute expiry is stored, so later travel or changing the account's time zone does not move it. The rolling seven-day listing counter remains independent.
- **Priority support:** added `priority_support_enabled boolean NOT NULL DEFAULT false` to `user_entitlements`. No UI, enforcement, ranking effect, or RPC behavior reads or changes it. This resolves open item B conservatively while its business meaning remains undecided.
- **Admin identity and sessions:** the supplied schema is authoritative: `profiles.is_admin` gates admin access and `admin_sessions.token_hash` stores SHA-256 hashes of short-lived tokens. The alignment migration maps existing admin email records to profiles and updates the admin RPCs to this contract.
- **Payment schema gap:** no checked-in migration defines `support_payments` or the four named support RPCs, although the support and admin pages call them. The migration renames `support_payments` if present, then creates the documented `payments` contract if neither table exists. The existing support page RPC signatures and response keys are preserved.
- **Trusted payment settlement:** entitlement grants and paid listing mutations are only executable by `service_role`. `settle_paid_payment` is the trusted settlement entry point. This prevents a signed-in client from granting itself a plan, top-up, badge, or promotion.
- **Paynow mobile checkout:** Paynow's mobile endpoint is used for EcoCash PIN prompts. The browser stays on Metups; the Worker stores the transaction, verifies provider hashes and amount/reference, polls status, and handles callbacks. The Worker expects `PAYNOW_INTEGRATION_ID`, `PAYNOW_INTEGRATION_KEY`, and a valid `PAYNOW_AUTH_EMAIL` value.
- **Promotion and verification ranking weights:** used the requested provisional values (+0.30 featured, +0.15 verified). They need tuning against real search ordering.

## Release behavior

All feature flags are inserted disabled and existing flag values are preserved on re-run. The insert trigger bypasses listing limits and price caps when their flags are disabled. Quota and perk resolution are separate: `getQuota` reads the current plan, while `getPerks` reads the highest plan rank ever reached.

## Schema validation still needed

The repository has no configured database URL or local Supabase/Postgres test harness, so SQL migrations and pgTAP tests could not be executed here. In particular, apply the migration to a disposable copy first and verify legacy `support_payments` column compatibility if that table exists in the live project. Configure Paynow credentials and settlement callbacks before enabling paid checkout.

The supplied schema snapshot confirms `profiles.is_admin`, `payments`, and hashed `admin_sessions`. The new alignment and Paynow migrations target those structures. Apply both new migrations after the existing subscription migration and inspect the live database's legacy columns before rollout.

## Keep checkout on Metups

- Removed the support page's Paynow hosted checkout navigation, including its hard-coded fallback payment URL. That fallback was unsafe because it was not tied to the submitted amount or payment record.
- Chose Pesepay Embedded Checkout for card payments because its documented embedded flow can render in the current Metups page. Paynow's card/web flow returns a hosted URL, so it cannot satisfy the no-Paynow-redirect requirement; Paynow can remain an in-page mobile-money option only.
- Until the embedded provider endpoint and credentials are configured, the subscription RPC rejects card checkout instead of returning a redirect mode. Paynow is used for EcoCash mobile prompts only.
- Pesepay card checkout is still not live. The Paynow mobile flow uses Worker configuration and adds callback/status handling; apply the database migration and configure the Worker route before taking live requests. Details and official provider references are in [the provider architecture](docs/payment-provider-architecture.md).
- Redesigned `support.html` around only name, mobile number, and amount. The EcoCash button now starts an on-page PIN prompt through Paynow and waits for the provider result. Card payment remains disabled until Pesepay Embedded Checkout is configured. Removed email, messages, transaction-reference collection, and the misleading success screen.

## Unified checkout and gated monetization

- Reuse one compact checkout page for support and all paid entitlements. It obtains the amount and purpose from the authenticated payment record, then starts the EcoCash PIN prompt through Paynow; clients cannot choose arbitrary entitlement prices.
- The listing promotion checkbox starts checkout before inserting a new listing. The Worker settles only after Paynow confirms payment; the settlement RPC then publishes and promotes the stored draft. Existing listings can be promoted from the seller dashboard. Promotion badges render only in that seller dashboard.
- The seller plan page and upgrade/top-up controls remain hidden or redirect while `premium_plans` is disabled. Listing quotas and price caps remain controlled by their own flags.
- Reaching the weekly limit opens plan/top-up choices only after monetization is enabled. A plan grant updates the allowance and leaves the rolling listing counter untouched. A top-up adds the current plan's block size and expires at the buyer's local same-time seven-day mark.
- Kept the existing plan, top-up, price-cap, and promotion prices unchanged. Seller plan cards explain that upgrading changes the maximum allowance without replenishing already-used listings.

## Resolve the support payment 405

- Keep browser payment requests on `metups.com` with a Pages function proxy to the existing `whatsapp.metups.com` Worker hostname. Payment endpoints use `/api/payments/*` paths on that same Worker, so no separate `api.metups.com` DNS record or Worker is required.
