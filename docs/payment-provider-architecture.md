# Payment provider switching: embedded Pesepay and in-page Paynow

## Goal

Keep every checkout in the Metups page. Users must never be sent to a Paynow hosted checkout. Switching gateways should change one server configuration value; product pages, subscriptions, promotions, support, and admin review should continue using the same `payments` rows and RPCs.

## Current support page state

The support page now captures only name, phone number, and amount. It creates a pending support request and shows that no mobile-money prompt has been sent. The phone is exposed to the admin payment review RPC so the operator can follow up. The card option is visibly disabled until Pesepay Embedded Checkout credentials and endpoints are configured. Do not describe the saved request as a completed or initiated payment.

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

Add a payment service behind the existing backend Worker. Browser code calls one authenticated Metups endpoint and never contacts either gateway directly. The Worker:

1. Validates the Supabase bearer token and obtains the caller's user ID.
2. Creates or validates the pending `payments` record using the existing purpose and amount rules.
3. Selects a provider adapter using `PAYMENT_PROVIDER` (`paynow` or `pesepay`).
4. Creates the gateway transaction, then stores its provider reference, checkout URL, poll URL, and initial status in the same payment row.
5. Returns one normalized response to the browser: `{ mode: 'embedded', checkoutToken, providerReference }` for Pesepay card checkout, or `{ mode: 'in_page', instructions, pollUrl }` for an in-page/mobile flow. It never returns a URL for `window.location` navigation.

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

- **Paynow:** permit only `sendMobile()` methods that initiate and confirm on the Metups page (for example, EcoCash/OneMoney). Do not use Paynow `send()` for cards because it returns a hosted redirect URL. If the selected Paynow method would require hosted checkout, return a clear unsupported-method error and keep the current page open. Verify poll results and callback hashes server-side. Keep Paynow's integration ID/key as Worker secrets.
- **Pesepay:** use Embedded Checkout, not Hosted Checkout. Mount its checkout element in Metups and let it collect payment details in the provider's secure frame. Its integration endpoints require an encrypted `{ payload }` envelope using AES-256-CBC, a 32-character application encryption key, and the first 16 key characters as IV. Keep both integration and encryption keys as Worker secrets. Verify callback/status with Pesepay's server API before settling. If the embedded element fails to load, show an error/retry option in place; do not fall back to a hosted redirect.

Official references: [Paynow Node.js quickstart](https://developers.paynow.co.zw/docs/paynow/nodejs_quickstart/), [Paynow callback status fields](https://developers.paynow.co.zw/docs/paynow/status_update/), [Pesepay Embedded Checkout](https://developers.pesepay.com/embedded-checkout/), [Pesepay embedded quickstart](https://developers.pesepay.com/embedded-checkout/quickstart/), [Pesepay encryption guide](https://developers.pesepay.com/security/encryption/), [Pesepay integration choice](https://developers.pesepay.com/getting-started/choose-your-integration/).

## Switching providers

Set `PAYMENT_PROVIDER=paynow` or `PAYMENT_PROVIDER=pesepay` in the Worker environment. Store both providers' credentials as separate secrets before switching. Keep provider keys out of frontend runtime config and SQL. Deploy the config change, then run a small sandbox payment and callback reconciliation before routing live traffic. Existing payments keep their recorded `provider`; status checks must dispatch by that row value, not by the current default provider. Paynow card/web checkout is intentionally unavailable under the no-redirect requirement; use Pesepay Embedded Checkout for cards.

## Required schema reconciliation before implementation

The supplied database snapshot has `admin_sessions(token_hash)` while this repository's admin SQL uses `admin_tokens(token)`. Update the new admin RPCs to the live session validator or migrate the session schema deliberately; do not assume `_admin_check_token` works against the supplied snapshot. The live `payments` table also already has `purpose`, `metadata`, `method`, and `reference`, so migrations should add only missing gateway columns and must not create a parallel payments table.

## Rollout sequence

1. Reconcile profile/admin/payment migrations to the supplied schema and run the self-escalation test first.
2. Add provider fields and the normalized Worker endpoint while all feature flags remain off.
3. Implement and sandbox-test each provider adapter and callback verification independently.
4. Test duplicate callbacks, wrong amount/reference, timeouts, cancellations, and provider outages; only verified paid states may settle.
5. Turn on paid purchase flows in the feature flags after support tips and the admin payment view still pass their compatibility checks.
