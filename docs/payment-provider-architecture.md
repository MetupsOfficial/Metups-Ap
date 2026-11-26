# Payment provider switching: embedded Pesepay and in-page Paynow

## Goal

Keep every checkout in the Metups page. Users must never be sent to a Paynow hosted checkout. Switching gateways should change one server configuration value; product pages, subscriptions, promotions, support, and admin review should continue using the same `payments` rows and RPCs.

## Current support page state

The support page captures name, EcoCash phone number, and amount. The current implementation sends an in-page Paynow mobile-money request, then polls Paynow from the Worker and verifies signed result callbacks. It is not active until the migration is applied and Worker values `PAYNOW_INTEGRATION_ID`, `PAYNOW_INTEGRATION_KEY`, and `PAYNOW_AUTH_EMAIL` are installed. The Paynow integration must have EcoCash enabled. The card option stays disabled until Pesepay Embedded Checkout is implemented and configured.

## Existing schema mapping

The supplied live schema already has `public.payments`. Keep it as the only payment table. Preserve its existing support fields and add provider-neutral gateway fields where needed:

| Field | Meaning |
| --- | --- |
| `purpose` | `support_tip`, `plan_purchase`, `extra_listings`, `verified_badge`, or `featured_listing` |
| `metadata` | Purpose-specific details such as `plan_code`, `listing_id`, and `duration_days` |
| `method` | Customer channel: `ecocash` or `card` |
| `payment_method` | Legacy support-page compatibility; do not use as the provider selector |
| `provider` | Gateway that created this transaction: `paynow` or `pesepay` |
| `reference` / `reference_number` | Metups and gateway references, respectively |
| `paynow_poll_url` | Preserve for old Paynow rows; add a provider-neutral `provider_poll_url` for new payments |
| `checkout_url` | Must remain unused for browser navigation; retain only for legacy reconciliation if needed |
| `provider_status` | Last verified status reported by the gateway |

Existing payments must be backfilled to `provider='paynow'` only after the old rows are confirmed to be Paynow transactions. `method` remains the customer payment channel; `provider` remains the payment gateway.

## Server boundary

The payment service runs in the backend Worker on the same-origin route `metups.com/api/payments/*`. This lets the support form use relative `/api/payments/*` requests while keeping payment credentials and provider calls in the Worker. Public support requests are validated and rate-limited by phone; authenticated purchase flows should validate the Supabase bearer token. The Worker:

1. Validates request fields, limits repeated EcoCash prompts per phone, and checks there is no pending prompt.
2. Creates a pending `payments` row through its service-role Supabase client.
3. Calls Paynow's mobile endpoint with EcoCash method, phone, amount, and a signed result URL. Paynow integration credentials remain on the Worker.
4. Stores the Paynow reference, poll URL, and initial state in the same payment row.
5. Returns instructions to the browser, which stays on Metups and polls the Worker status endpoint. Paynow posts its signed callback to `metups.com/api/payments/paynow/callback`; the Worker verifies the response/callback hashes, merchant reference, and amount before marking a payment verified.

The browser return URL is informational only. The payment is fulfilled only after a signed/verified provider callback or a server-to-server status check confirms the expected reference, amount, currency, and successful status. Fulfillment calls the service-role-only settlement RPC once; repeated callbacks are idempotent.

## Adapter contract

```js
{
  providerCode: 'paynow' | 'pesepay',
  createCheckout({ amount, currency, merchantReference, method, phone, email, resultUrl, returnUrl }),
  verifyCallback(request),
  getStatus({ providerReference, pollUrl })
}
```

Both adapters return the normalized response above and a normalized terminal state (`paid`, `pending`, `cancelled`, `failed`, or `refunded`). Provider-specific fields stay inside the adapter and the `payments` gateway columns. The browser renders Pesepay's embedded checkout inside the current page; card fields are hosted in Pesepay's cross-origin frame and never pass through Metups. For mobile money, the user receives an in-page prompt/instructions and the page polls the backend status endpoint. A bank's 3-D Secure challenge can still be controlled by the card issuer; the application itself must not navigate to Paynow or another hosted checkout.

## Provider-specific behavior

- **Paynow:** support EcoCash `sendMobile()` for an in-page PIN prompt and poll. The Paynow integration must have EcoCash enabled in its merchant settings. Do not use Paynow `send()` for cards because it returns a hosted redirect URL. Verify initiation responses, poll results, callback hashes, amount, and merchant reference server-side. Keep `PAYNOW_INTEGRATION_ID`, `PAYNOW_INTEGRATION_KEY`, and the account email in Worker configuration; Paynow's mobile flow expects a valid `authemail` value.
- **Pesepay:** use Embedded Checkout, not Hosted Checkout. Mount its checkout element in Metups and let it collect payment details in the provider's secure frame. Its integration endpoints require an encrypted `{ payload }` envelope using AES-256-CBC, a 32-character application encryption key, and the first 16 key characters as IV. Keep both integration and encryption keys as Worker secrets. Verify callback/status with Pesepay's server API before settling. If the embedded element fails to load, show an error/retry option in place; do not fall back to a hosted redirect.

Official references: [Paynow mobile transaction](https://developers.paynow.co.zw/docs/paynow/initiate_mobile_transaction/), [Paynow Node.js quickstart](https://developers.paynow.co.zw/docs/paynow/nodejs_quickstart/), [Paynow hash generation](https://developers.paynow.co.zw/docs/paynow/generating_hash/), [Paynow callback status fields](https://developers.paynow.co.zw/docs/paynow/status_update/), [Pesepay Embedded Checkout](https://developers.pesepay.com/embedded-checkout/), [Pesepay embedded quickstart](https://developers.pesepay.com/embedded-checkout/quickstart/), [Pesepay encryption guide](https://developers.pesepay.com/security/encryption/), [Pesepay integration choice](https://developers.pesepay.com/getting-started/choose-your-integration/).

## Switching providers

Paynow is currently used for EcoCash PIN prompts. Store `PAYNOW_INTEGRATION_ID`, `PAYNOW_INTEGRATION_KEY`, and `PAYNOW_AUTH_EMAIL` in Worker configuration; never put credentials in frontend runtime config or SQL. Deploy the migration and Worker, then use Paynow's test-mode numbers for a sandbox check. Existing payments keep their recorded `provider`; status checks dispatch by that row value. Paynow card/web checkout stays unavailable under the no-redirect requirement; use Pesepay Embedded Checkout for cards when credentials and the browser element are ready.

## Required schema reconciliation before implementation

The supplied database snapshot has `admin_sessions(token_hash)` while this repository's admin SQL uses `admin_tokens(token)`. Update the new admin RPCs to the live session validator or migrate the session schema deliberately; do not assume `_admin_check_token` works against the supplied snapshot. The live `payments` table also already has `purpose`, `metadata`, `method`, and `reference`, so migrations should add only missing gateway columns and must not create a parallel payments table.

## Rollout sequence

1. Reconcile profile/admin/payment migrations to the supplied schema and run the self-escalation test first.
2. Add provider fields and the normalized Worker endpoint while all feature flags remain off.
3. Implement and sandbox-test each provider adapter and callback verification independently.
4. Test duplicate callbacks, wrong amount/reference, timeouts, cancellations, and provider outages; only verified paid states may settle.
5. Turn on paid purchase flows in the feature flags after support tips and the admin payment view still pass their compatibility checks.
