# Subscription billing handoff

This handoff describes the work needed to take Leverage from the offline
Subscription preview to Stripe sandbox and then live billing.

## Before integrating Stripe

The preview uses sample data and can be reviewed without Stripe. The Stripe
integration needs a maintainer-run subscription service, an authenticated
owner binding, and a webhook receiver. Record how the Mac app reaches the
service in an ADR before building FR-007 through FR-020, as required by
FR-024. Declare the external service and any SDK in the
integration PR under AR-004, including applicable terms or license, pinned API,
webhook and SDK versions, and justification.
[Subscription PRD](../PRD.md#subscription),
[architecture rules](../ARCHITECTURE.md#rules).

## Configure the Stripe environments

- Choose one Stripe account for each deployment environment, or use a Stripe
  sandbox and live mode within one account. Keep keys, webhook destinations,
  signing secrets, Customers, Products, Prices, portal configurations and
  service data separate by environment. Use a restricted API key with the
  permissions the service needs, or the appropriate server-side secret key if
  restricted permissions cannot cover those operations. Keep the API key and
  each endpoint's signing secret in the hosted service's secret store.
  [Stripe API keys](https://docs.stripe.com/keys#sandbox-versus-live-mode),
  [Stripe webhooks](https://docs.stripe.com/webhooks).
- Create a separate recurring Price in each environment for each plan of
  FR-007, at the price, currency and interval FR-007 gives. Configure the
  service to map stable plan keys to those Price IDs. The code limits
  Checkout to cards and Link through `allowed_payment_method_types:
  ["card", "link"]` (Apple Pay and Google Pay come through card). The
  Dashboard's default payment method configuration must keep card, Link and
  Apple Pay turned on; other methods turned on there are never offered.
  Enable payment-method updates in the customer portal. Configure receipt
  delivery and trusted, fixed HTTPS URLs for Checkout success and cancel and
  for the portal return. Verify the environment, account, Price amounts,
  currency and intervals, portal and payment-method settings, and browser
  return URLs before enabling billing. Register a publicly reachable HTTPS
  webhook endpoint, configure its event subscriptions, and confirm signed
  delivery in Stripe. [Checkout Sessions](https://docs.stripe.com/api/checkout/sessions/create),
  [portal configuration](https://docs.stripe.com/customer-management/configure-portal),
  [Stripe receipts](https://docs.stripe.com/receipts).
- Checkout opens as FR-009 says, and Stripe collects all payment details.
  Include Safari on a Mac with compatible Touch ID or an iPhone in the test
  matrix. Confirm, as the PRD's open decision on Stripe's details asks, that
  hosted Checkout needs no merchant domain registration for Apple Pay.
  [Stripe Apple Pay](https://docs.stripe.com/apple-pay?platform=web),
  [wallet product support](https://docs.stripe.com/payments/wallets#product-support).

### Configuration to collect

| Service setting | Stripe or deployment source |
| --- | --- |
| Stripe API key | Secret store entry for the selected Stripe environment |
| Webhook signing secret | Secret store entry for that environment's Stripe webhook destination |
| The Price ID of each plan of FR-007 | One recurring Price per plan from that environment |
| Payment methods | Stripe Checkout and portal configuration for the selected environment |
| Portal configuration ID, if overriding the default | That environment's Customer Portal configuration |
| Service base URL and return URLs | Approved HTTPS host, with fixed paths for browser return and signed webhooks |

Cards, Link and Apple Pay use the Stripe environment and its payment-method
settings, which must keep them turned on. The code limits Checkout to card and
Link through `allowed_payment_method_types`, an upper bound that Stripe
filters by what the configuration enables. To verify, open a session in the
sandbox and confirm that the `payment_method_types` Stripe returns for it
contains `card` and nothing beyond `card` and `link`. The sandbox's default
configuration turns on 18 methods, including asynchronous buy-now-pay-later
and wallet methods whose refunds, disputes and summaries are untested; they
are never offered. The service cannot add methods beyond card and Link. They
do not need separate Leverage credentials. Keep the preview
available as a separate mode so adding server secrets cannot turn a simulated
flow into a live payment.

## Implement the billing flow

- Bind the owner to the service-issued owner ID and to the Stripe Customer for
  that environment. The service verifies that binding and authorizes every
  billing operation. FR-022 says what identifies the owner to the service and
  what Stripe receives. The account's email is the Customer's: the service
  sets a changed Customer email back on `customer.updated`. Turning off
  email updates in every portal configuration is recommended, since Stripe
  reports no change made there; the service warns of a configuration that
  allows them and still opens the portal. For plan selection, the Mac app supplies a stable plan
  key and authenticated owner context. The service resolves the Price and
  controls session creation. Besides the secret key of FR-021, signing
  secrets and Stripe client secrets also stay off the Mac. Email alone is
  insufficient for authentication.
- Today the owner's sign-in is checked only by the server on the owner's own
  Mac, and nothing verifies the sign-in email, so neither proves anything to
  the service. The ADR of FR-024 settles what the Mac app presents to the
  service, where that is kept on the Mac, how the binding is recovered on
  another Mac or revoked, and whether the email is proven before it is bound
  to a Customer.
- Serialize Checkout creation for the owner, deduplicate repeated requests and
  use Stripe idempotency keys for writes. Reopen the same pending Checkout
  session. Expire open sessions on Cancel and reconcile a completion that wins
  the race with expiration. Verify that duplicate or concurrent attempts
  cannot create a second subscription. [Expire a Checkout Session](https://docs.stripe.com/api/checkout/sessions/expire).
- Use provider responses and browser URLs to open Stripe pages. The app reads
  subscription state from the service and refreshes while Checkout is pending
  and after browser return. Base paid state and any future access decision on
  service reconciliation after a signed Stripe event. Verify the webhook's
  signature over the raw request body, match the environment and owner binding,
  deduplicate event IDs and make updates idempotent. Handle retries and
  out-of-order delivery by reconciling current Stripe objects for the related
  Customer, subscription and invoice. Cover Checkout completion and expiration,
  subscription updates and end, invoice payment and failure, and changes to the
  effective payment method. [Checkout fulfillment](https://docs.stripe.com/checkout/fulfillment),
  [subscription webhooks](https://docs.stripe.com/billing/subscriptions/webhooks),
  [Stripe webhooks](https://docs.stripe.com/webhooks).
- Return what the Subscription page of FR-012 shows. Update, View and the
  Needs you button open the Stripe pages of FR-013 and FR-018 for the bound
  Customer. Verify which methods actually appear in the portal update flow.
  If that flow falls short of FR-013, research Stripe-hosted Checkout setup
  mode and confirm wallet availability before proposing it. A portal update
  may change only the customer default. Check that recovery uses the effective
  subscription payment method and that the failed invoice is paid before
  undoing the three changes of FR-017.
  [Portal deep links](https://docs.stripe.com/customer-management/portal-deep-links),
  [Checkout setup mode](https://docs.stripe.com/payments/checkout/save-and-reuse?payment-ui=stripe-hosted),
  [payment retry behavior](https://docs.stripe.com/billing/revenue-recovery/smart-retries#payment-method-ordering).
- Change the existing subscription using the owner's decision on timing and
  proration. Cancel as FR-015 says, by scheduling the end at the paid period
  in Stripe. A failed payment stays within FR-020. Wire the single Needs you
  item and macOS notification as called for by FR-018.
- Keep the service's data limited to billing and owner binding. Keep
  subscription state on the Mac as FR-023 says, holding only the payment
  summary of FR-016. Keep card numbers, CVC, secrets and customer data out of the
  repository, operational logs and Leverage event log. Keep raw webhook bodies,
  receipt URLs and hosted session URLs out of logs.

## What is built

The subscription service runs inside the hosted account service
(`accounts/`), as ADR 0023 decides. Its routes, configuration and state
shape are in the [service guide](../../accounts/README.md#subscription-routes),
and turning it on is in [Billing](../../infra/accounts/README.md#billing).

- [x] The `stripe` gem pinned to 21.1.0, its pinned API version, and the
  key and signing secret read from the environment, which the web task
  fills from Secrets Manager.
- [x] Tables of its own: the Customer binding per account and environment,
  the subscription snapshot with the payment-due deadline (first failed
  attempt plus 14 days), Checkout requests and attempts, and handled
  event ids. No card number or security code.
- [x] Checkout per plan in subscription mode with Stripe Tax, one open
  attempt per owner, reopening for the same plan and expiry for another or
  on Cancel; the customer portal, with optional flows for the payment
  method, a plan change and cancellation; the state read the Mac decodes.
- [x] Idempotency keys on every write to Stripe.
- [x] Recovery with the new card (FR-019). The portal's payment method
  flow sets only the Customer's default, and Stripe retries a failed
  invoice on the subscription's own payment method first, which Checkout
  set; the sandbox rehearsal of 2026-12-07 saw the retry stay on the
  failing card. So when a `customer.updated` event shows that the
  Customer's default card changed, and the new card is not the
  subscription's, the service sets it as the `default_payment_method` of
  an active, trialing or past due subscription. While a payment is due it
  then pays the open invoice with that card. Both requests carry the
  event id in their idempotency keys. A decline is left to
  `invoice.payment_failed`. An unpaid subscription is skipped, because
  Smart Retries run for two weeks and then cancel the subscription
  ([the operator's setup](../../infra/accounts/README.md)), so the service
  never sees one.
  [Payment method ordering](https://docs.stripe.com/billing/revenue-recovery/smart-retries#payment-method-ordering).
- [x] The webhook: signature over the raw body, environment match,
  deduplication by event id, and reconciliation from Stripe's current
  objects for Checkout, subscription, invoice and Customer events.
- [x] A bounded read again for a missed event (FR-021): while the owner
  has an open Checkout attempt or request, a completed attempt that names
  no subscription, or a payment due, the state read asks Stripe for those
  Checkout Sessions, the Customer's subscriptions and the failed invoice,
  and settles them through the webhook's own code. It does so at most
  once per owner every 30 seconds, kept in the database so that every web
  process shares the limit, and holds no lock while Stripe answers. A
  Stripe failure leaves the stored state as it was, and Stripe's delivery
  of the event again stays the backstop.
- [x] Tests with Stripe stubbed at the HTTP layer, including a scan of the
  logs and rows for keys, page URLs, bearers and event bodies.
- [x] The Mac's client of the service, the Subscription page and its
  buttons.
- [x] The receipts read from Stripe, a plan change that charges an upgrade
  at once and credits a downgrade on the next invoice
  ([ADR 0053](../adr/0053-upgrades-are-paid-when-made.md)), cancelling at the end of the paid period without a Stripe
  page, the next payment's amount from Stripe's invoice preview, and the
  end of the paid period while a payment is due. The details are in the
  [ADR's addendum](../adr/0023-the-subscription-service.md#addendum-managing-the-subscription-from-the-app).
- [x] A purchase gate, `BILLING_PURCHASE_ACCOUNTS`, that lets every
  account, no account or only listed accounts open a Checkout or change
  the plan from the app, while the plan list, the state read, receipts,
  the portal, cancelling and the webhook keep working. It lets the
  operator limit purchases to test accounts while the service runs on
  sandbox keys and pause new purchases at the live cutover; turning
  billing off is not a pause, because the webhook stops with it. See
  [Pausing purchases](../../infra/accounts/README.md#pausing-purchases)
  and the [purchase gate](../../accounts/README.md#purchase-gate).
- [ ] The Stripe sandbox setup and the sandbox checks below.

## Owner decisions and sandbox acceptance

The owner decided mid-month plan changes on 2026-12-08
([ADR 0053](../adr/0053-upgrades-are-paid-when-made.md)): upgrades charge
the prorated difference at once, and downgrades are credited on the next
invoice. The owner still settles plan inclusions, subscriber support, use
without a subscription, the failed-payment deadline and what happens after
it, the service host, privacy notice and sales tax. The preview marks plan
inclusions as pending and uses sample dates and billing states. Set live
copy, retry settings, and any access policy only after the owner decides
them. [PRD open decisions](../PRD.md#open-decisions).

Before enabling live billing, run the PRD's acceptance checks in Stripe
sandbox. Pay for Plus in the browser and verify the app updates without a
restart. Test cards, Link and eligible Apple Pay for initial Checkout and test
each in Update, including whether it can pay a failed renewal. Check receipt
links, renewal failure and recovery, one Needs you item, and an in-progress run
that continues. Exercise cancellation during Checkout, duplicate Checkout
attempts, plan changes, cancellation at the paid-period end, missing or forged
webhooks, and duplicate and out-of-order deliveries. Verify that an owner
cannot read or change another owner's subscription, and inspect the repository,
operational logs and event log for customer data, card data and secrets. Repeat
configuration and reachability checks against the separate live environment
before turning it on.
[PRD acceptance criteria](../PRD.md#acceptance-criteria-for-subscription),
[Stripe sandbox testing](https://docs.stripe.com/billing/testing).

## What the Mac does

The Mac app's side of FR-007 to FR-020 is built against the service's
routes. It reaches them only in the public build, which holds the hosted
session; other builds show no subscription and say subscriptions are not
available.

- [x] A client of the service at the account host with the native session
  bearer: the state read with the payment method summary of FR-016, kept
  in `subscription-accounts-v3.json`; Checkout, Cancel and the portal; each refusal
  told apart (401, 402, 409, the service's own 502 and 503, a proxy's 5xx).
  Stripe's page URLs go to the browser and into no log.
- [x] The plans, the Subscribe sheet, Checkout in the default browser, the
  waiting sheet with Open checkout again and Cancel, and "You're on
  [plan]" once the payment goes through. The app reads the subscription
  every three seconds while waiting and each time it comes to the front.
- [x] The Subscription page: the plan and price, the next payment with
  the amount Stripe will charge (the plan's price when the service cannot
  report it), what the plan includes, the payment method, a failed
  payment's banner and deadline, and Cancel subscription with its end
  date, also while a payment is due.
- [x] Update opens the customer portal at its payment method flow. The
  account menu's Subscription entry and the Needs you item's two buttons
  open the page and Stripe's payment page.
- [x] Receipts listed in the app, newest first, each with its date, amount,
  plan, Paid and View, which opens Stripe's invoice page (FR-012, FR-013).
  When they cannot be read, View receipts opens the portal's own list.
- [x] A plan change applied from the plan the owner chose (FR-014), with
  no Stripe page; an upgrade whose payment fails or needs authentication
  links to Stripe's invoice page (ADR 0053).
- [x] Cancel at the end of the period from the app's own question (FR-015),
  with no Stripe page.
- [ ] Checked by a person in the running app, and the sandbox checks below.
