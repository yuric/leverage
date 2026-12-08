# 0023. The subscription service

Status: Accepted

The owner delegated these decisions to the orchestrator on 2026-11-30.
They were chosen in the first orchestrated run and are awaiting the
owner's review. Merging with status `Accepted` is that review.

## Context

The owner pays for Leverage with a monthly subscription through Stripe
([Subscription](../PRD.md#subscription)). Stripe needs a secret key and
sends events to a public HTTPS address, and neither can live on the
owner's Mac, so FR-021 asks for a service the maintainer runs. FR-024
asks for this ADR, naming the service under rule AR-004 and how the app
reaches it, before any of FR-007 to FR-020 is built.

The [billing handoff](../subscription/billing-handoff.md) left one
question for this ADR: what the Mac presents to the service, where it is
kept, how the binding is recovered or revoked, and whether the email is
proven before it is bound to a Stripe Customer. Since it was written,
[ADR 0020](0020-hosted-leverage-accounts.md) and
[ADR 0021](0021-host-the-account-service-on-aws.md) added a hosted
account service on AWS (`accounts/`). Its account has an immutable UUID,
and it issues a native session only to an account whose email is
verified (`User#usable?`, `UserSession.lookup`). The app keeps that
session's bearer in its Keychain session store and sends it to the
account host (`HostedSessionClient`, `HostedAccountAccess`).

The PRD's open decisions on plans, use without a subscription, failed
payments, plan changes, support, the host, privacy, tax and Stripe's
details are answered below.

## Decision

### Plans, and use without a subscription

1. Every plan includes the whole app. The plans differ in support only:
   - Starter, $7 a month: community support through GitHub.
   - Plus, $20 a month: private email support, answered within three
     business days.
   - Pro, $100 a month: private email support, answered within one
     business day.

   The plan cards' wording is a placeholder for the owner to write.
   Since the second addendum these are the plans the service starts
   with; an admin changes them on the admin page.
2. With no subscription the app works fully and nothing is limited. The
   account row's second line reads "No subscription" (FR-001).
3. A failed payment is retried by Stripe for 14 days, and the app shows
   that date (FR-017). At that date the subscription ends, and private
   support with it. Nothing in the app stops (FR-020). Stripe is set to
   Smart Retries over 2 weeks, with "Cancel the subscription" when the
   retries fail ([Automate payment retries](https://docs.stripe.com/billing/revenue-recovery/smart-retries)).
   The service shows the date as the first failed attempt of the invoice
   plus 14 days.
4. A plan change in the middle of a month (FR-014) uses Stripe's default
   proration, `proration_behavior=create_prorations`: the difference is
   added to, or credited on, the next invoice. Nothing is charged at the
   moment of the change ([Prorations](https://docs.stripe.com/billing/subscriptions/prorations)).

   Note of 2026-12-08: for a customer's upgrade, this decision is
   superseded by [ADR 0053](0053-upgrades-are-paid-when-made.md), which
   charges the prorated difference when the change is made. A downgrade
   and an admin's change still follow it.
5. [MAINTENANCE.md](../../MAINTENANCE.md) says that subscribers get the
   support of their plan, and that everyone else, as the MIT License
   says, is owed none.

### Where the service runs, and how the app reaches it

1. The subscription service is part of the hosted account service in
   `accounts/` (ADR 0020, ADR 0021): the same Rails application, image,
   ECS web task and RDS database, in tables of its own. It is not a
   second service, host or database.
2. The app reaches it over HTTPS at the account host, as it already does
   for sign-in, with the native session bearer it already holds. The
   bearer stays where the hosted session is kept today, the app's
   Keychain session store. Signing out, password recovery and an expired
   session revoke it, and with it every billing call. A new Mac recovers
   the binding by signing in to the same hosted account. The local
   Leverage API does not hold the bearer and does not call the service.
3. The owner is bound to one Stripe Customer by the hosted account. The
   binding row holds the account's UUID, which is the "id the service
   issues" of FR-022, and the Customer's id. It is made only for an
   account whose email is verified, which every account with a native
   session is, and the verified email is what Stripe receives for
   receipts. An email alone never authorizes a call.
4. The service answers the app's billing calls only for the owner of the
   bearer: read the subscription, open or reopen Checkout for a plan,
   expire a pending Checkout, open Stripe's page for updating the payment
   method, change the plan, and cancel at the end of the paid period. The
   app sends a plan key (`starter`, `plus`, `pro`); the service maps it
   to the Price of the current Stripe environment.

### Checkout and Stripe's pages

1. Checkout is Stripe-hosted Checkout in `subscription` mode, opened in
   the owner's default browser (FR-009), with cards, Link and Apple Pay.
   Stripe's documents confirm that:
   - Link and Apple Pay are supported in Checkout and carry no "not
     supported when using Checkout in subscription mode" note, and both
     are supported in Subscriptions and in the customer portal
     ([wallets product support](https://docs.stripe.com/payments/payment-methods/payment-method-support#product-support)).
   - Apple Pay needs no domain registration for hosted Checkout: "For
     Payment Links or hosted Checkout, Apple Pay works with no additional
     configuration"; registration is needed only for Elements or embedded
     Checkout ([Apple Pay](https://docs.stripe.com/apple-pay?platform=web)).
2. Update (FR-013) opens Stripe's customer portal for the bound Customer.
   View opens the invoice's Stripe-hosted page.
3. Stripe Tax is on: Checkout and the subscription calculate tax
   automatically ([Collect tax with Checkout](https://docs.stripe.com/tax/checkout)).
4. Choosing twice never starts two subscriptions (FR-011). Opening
   Checkout locks the owner's account row, as `UserSession` already does
   for sign-in, and reopens the owner's one open Checkout Session for the
   same plan instead of creating another. A unique index allows one open
   attempt per owner. The service refuses Checkout while the owner has a
   subscription that has not ended; Change plan handles that case.
   Cancel expires the open session. A completion that wins the race with
   expiry is kept, and the app shows it.

### Webhooks and writes to Stripe

1. Stripe sends events to one fixed HTTPS path on the account host. The
   web task verifies the `Stripe-Signature` header over the raw body with
   the endpoint's signing secret and Stripe's timestamp tolerance, and
   refuses an event whose `livemode` does not match the service's
   environment.
2. Each event id is recorded with a unique index before it is handled. A
   repeated id answers success and does nothing. An event is treated as a
   signal only: the service fetches the current Customer, subscription
   and invoice from Stripe and replaces its snapshot, so retried and
   out-of-order deliveries settle to Stripe's current state. A failure
   answers an error status, and Stripe delivers the event again.
3. The events handled are Checkout completion and expiry, subscription
   creation, update and deletion, invoice payment and failure, and
   changes to the Customer's default payment method.
4. Every write to Stripe carries an `Idempotency-Key` derived from the
   service's own row (the Checkout attempt, the plan change or the
   cancellation), so a retried request never repeats a write.

### What is stored

The service's tables hold, per hosted account: the Stripe Customer id and
environment; the subscription id, plan key, status, current period end,
`cancel_at_period_end`, and, while a payment is due, the failed invoice's
id, amount, the date of its first failure and the date it ends; the
payment method summary of FR-016 (its kind, and for a card its brand,
last four digits and expiry date); the open Checkout attempt; and the
handled event ids. Receipts are read from Stripe when the app asks and
are not stored. No card number or security code reaches the service,
since Stripe's pages collect them. The service stores no task, project,
rule, credential or event of the owner's (FR-022). Raw webhook bodies,
Checkout and portal URLs and receipt URLs are never logged.

### Secrets and environments

1. One Stripe account. Development and tests use a Stripe sandbox. Live
   mode is used only after the owner's go-live. No live key is ever used
   in a test, and automated tests call no Stripe endpoint at all.
2. The Stripe API key, a restricted key where its permissions cover the
   calls, and the webhook signing secret are Secrets Manager entries
   loaded by the web task's execution role, as its database password and
   signing secret are (ADR 0021,
   [account operations](../../infra/accounts/README.md)). The web task receives both. The settlement worker receives only the
   API key. They are never on the owner's Mac or in this
   repository (FR-021).

### Deleting an account that has a Stripe Customer

Answered by the owner on 2026-11-30. While Stripe would still bill the
account's subscription, that is while it has not ended and either a
payment is due or another period follows, deletion of the hosted account
(FR-086) is refused on the web and on the Mac with a message to cancel
the subscription first. A subscription set to end with its current
period takes no further payment, so it does not stop deletion; the rest
of the paid period is lost, and the deletion page says so. Otherwise the
account's Customer binding, subscription state and Checkout attempts are
deleted in the same transaction as the account. An open Checkout Session
is first expired in Stripe, with the attempt's idempotency key, so a late
payment cannot start a subscription that no account here knows of; a
payment that wins the race shows as a subscription and refuses the
deletion, and a failed expiry (or billing turned off) refuses it with a
retryable error, changing nothing (orchestrator decision, 2026-11-30).
That is the only Stripe call deletion makes: the Stripe Customer, its
payments and receipts stay in Stripe under Stripe's retention, linked to
no account. A live subscription counts in either environment, a sandbox
one only while the service runs in the sandbox. A live service cannot
expire a sandbox session, so an open sandbox Checkout refuses deletion
until its session can no longer be paid, at most about a day
([account service](../../accounts/README.md)).

### Dependency and service (AR-004)

- **Stripe**, an external service, used under the Stripe Services
  Agreement. Its REST API is pinned to the API version the gem below
  pins. Payments, cards, wallets, receipts, retries and tax need a
  payment processor; nothing in Leverage can do that.
- **The `stripe` gem** ([stripe-ruby](https://github.com/stripe/stripe-ruby)),
  MIT License, on rubygems.org; 21.1.0 is the current release on
  2026-11-30. The pull request that adds it to `accounts/Gemfile` pins
  the exact version, as that Gemfile does for every gem, and names it
  under AR-004 again. Plain HTTP was considered: the calls are few, but
  the gem is Stripe's own client, and it brings webhook signature
  verification with a constant-time comparison and a timestamp
  tolerance, idempotency keys with safe retries, and a pinned API
  version. Writing those by hand is where billing integrations go wrong.

This pull request records the decision and adds no dependency.

## Alternatives considered

- **A separate subscription service** with its own host and database. It
  would need a second way to authenticate the owner and a second
  deployment, for a handful of tables and calls. The account service
  already proves who the owner is.
- **Binding by email alone.** An email is not a credential, and the
  account's email may change while its UUID stays.
- **Embedded Checkout or Elements.** They need Apple Pay domain
  registration and put payment pages under Leverage's origin. Hosted
  Checkout keeps the card entirely on Stripe's page.
- **Limiting the app without a subscription.** The owner chose a fully
  working app, with support as the only difference.
- **Charging the proration at once** (`always_invoice`). It adds an extra
  charge in the middle of a month; Stripe's default carries the
  difference to the next invoice.
- **Plain HTTP to Stripe.** See the AR-004 declaration above.

## Consequences

- Billing depends on the account service's availability and its single
  database instance (ADR 0021). The app needs no subscription to work,
  so an outage hides only the subscription's state.
- The account service gains its first third-party dependency besides
  Rails, PostgreSQL, Puma, bcrypt and SES, and its first inbound calls
  from a third party, Stripe's webhooks.
- Leverage pays Stripe's processing, Billing and Stripe Tax fees, and is
  responsible for tax registrations where Stripe Tax reports they are
  due.
- The Privacy page linked from signup
  (`https://ageoflever.com/privacy.html`, not in this repository) must
  name Stripe as payment processor before live mode, and say that
  deleting a Leverage account leaves the Stripe Customer, its payments
  and receipts in Stripe under Stripe's retention.
- Private email support needs a monitored address and someone to answer
  it within the plans' times.

## What stays open

- The plan cards' copy, which the owner writes.
- The private support address.
- How the local API learns that a payment is due, for the Needs you item
  of FR-018, while keeping the state outside the event log (FR-023).
- Changing a hosted account's email: ADR 0020 keeps the UUID, but
  `accounts/` has no email change today. When it has one, the service
  updates the Customer's email.
- Whether the customer portal's payment method update offers Apple Pay
  and Link as Checkout does, and whether it pays a failed renewal. The
  documents list both wallets as supported in the portal; the sandbox
  checks of the billing handoff confirm it.

## Addendum: managing the subscription from the app

Added on 2026-12-01 by the pull request that closes the gaps the Mac's
Subscription page listed (task D5), for the owner to review with this
ADR. The service now answers the app's Change plan, Cancel subscription
and receipts itself, as the Decision above says it does, instead of
sending the owner to Stripe's portal to confirm again. Four details
differ from, or add to, the text above:

1. **Idempotency keys of a plan change and a cancellation.** The service
   keeps no row per plan change or cancellation. Their keys are derived
   from the subscription snapshot row and the moment it last changed
   (`subscription-<row>-plan-<plan>-<time>`, `subscription-<row>-cancel-<time>`).
   The owner's account row is locked for the call, and the snapshot takes
   Stripe's answer before the lock is released, so a retry of the same
   request repeats its key and a later change gets a key of its own.
   Choosing the plan Stripe already has, or cancelling a subscription
   already set to end, writes nothing.
2. **The next payment's amount is read, not stored.** For an active
   subscription the state read asks Stripe for a preview of the next
   invoice
   ([Create a preview invoice](https://docs.stripe.com/api/invoices/create_preview))
   and answers its `amount_due`, which includes tax, a plan change's
   proration and any credit. The read was answered from stored state
   alone before; when Stripe cannot answer, the amount is left out and
   the read still succeeds.
3. **Receipts are the paid invoices.** The receipts are the bound
   Customer's last 24 paid invoices
   ([List all invoices](https://docs.stripe.com/api/invoices/list)), each
   with its Stripe-hosted invoice page, which View opens, and its PDF.
   They are read when the app asks and are not stored, as above.
4. **No plan change once the subscription is set to end.** A change would
   leave a proration that Stripe still collects at the end of the period
   ([Cancel subscriptions](https://docs.stripe.com/billing/subscriptions/cancel)),
   so the service refuses it. Cancelling sets `cancel_at_period_end`
   ([Update a subscription](https://docs.stripe.com/api/subscriptions/update)).
   There is no route to undo a cancellation, since FR-015 shows no offer
   to stay.

## Addendum: plans kept by the service

Added on 2026-12-02 at the owner's decision that the plans come from the
service, so that a change to a plan reaches every Mac without a new app.
The plans were fixed in the service's code and in the app before. Now:

1. **A `plans` table holds them.** Each has a key (`starter`, `plus`,
   `pro`, or a new one), set once and never changed, which is what the
   subscription snapshot stores and the app sends; a name; the amount and
   currency of a month; what it includes; a support line; a position;
   Offered; its Stripe Price; and the Prices it used before. A migration
   creates the three plans above from the `STRIPE_PRICE_*` values of the
   environment it runs in, which nothing reads afterwards.
2. **The price follows Stripe.** An admin sets a plan's Price on the
   admin page; the service retrieves it, refuses one that is not an
   active, licensed, monthly recurring Price, and takes the amount and
   currency from it, so the app never shows a price Stripe does not
   charge. Prices cannot change, so a new price is a new Price. The
   former Price stays mapped to the plan, and its subscribers keep it
   until they change plan.
3. **The app reads `GET /subscription/plans`.** It needs no session and
   answers every plan in order, with `offered` false for a retired one so
   that the app can still name a subscriber's plan. It never includes a
   Stripe id. The app keeps the last answer beside the subscription state.
4. **Checkout and plan changes accept only offered plans.** Billing is
   configured when the Stripe secrets are set and every offered plan has
   a Price.

The choice of an admin-edited table over a shared fact file or Stripe is
recorded in
[ADR 0037](0037-subscription-plans-in-an-admin-edited-table.md).

## Addendum: plan features

Added on 2026-12-02 at the owner's decision that each plan unlocks a
fixed list of features. The contract, with the list, the defaults and the
answer of `GET /subscription/plans`, is
[docs/subscription/plan-features.md](../subscription/plan-features.md)
(FR-189 to FR-197). In the service:

1. **A `plan_features` table holds the settings**: one row for each plan,
   or for No subscription (no plan key), and feature, with On and a count
   where blank is unlimited. The feature list is fixed in code. A new plan
   copies No subscription's rows. A missing row is on and unlimited.
2. **The admin Settings page is the grid** that replaces the single live
   apps per account setting, which stays in `settings` unread. Each changed
   cell is one admin change, `feature_<feature>@<plan key or none>`.
3. **The live apps limit is the Hosted apps count** of the owner's plan,
   read by the hosting service as before. Its one change is to refuse
   the first app at a limit of 0, which the earlier setting never
   allowed.

## Addendum: renewal, revocation and billing history

This addendum supersedes the earlier restriction on resuming a scheduled
cancellation and the original admin grid layout. Admin Settings now
groups its feature controls by plan.

The [subscription changes](../admin/subscription-changes.md) use reviewed
operations in the hosted account database. A confirmation binds the user,
environment, subscription, prices, effective time and displayed amounts.
Stripe remains authoritative for subscription state, invoices and money
movement. The worker reconciles outstanding revocations with Stripe on a
separate thread so mail and hosting requests can still be delivered.

The account service records dated, attributed billing facts separately
from the field-only admin audit and the Mac workspace event log. Historical
imports use customer-bound Stripe objects. Deletion erases the account’s
activity. Pending settlements retain the provider references required to
recover a payment or refund, even if the account is deleted. The web and
worker use the API key. Webhook signature verification remains on the web.
