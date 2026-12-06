# 0037. Subscription plans in an admin-edited table of the account service

Status: Accepted

Accepted by the Master Orchestration Thread on 5 December 2026 under the
owner's delegation. It records a decision already built in pull request
[#142](https://github.com/yuric/leverage/pull/142), which carried out the
owner's decision of 2026-12-02 that the plans come from the account service
([ADR 0023's addendum](0023-the-subscription-service.md#addendum-plans-kept-by-the-service)).
The owner may reverse it.

## Context

Before #142 the plans were fixed in two places. The account service held
them in code (`Billing::PLANS`, with a Stripe Price id read from each of
`STRIPE_PRICE_STARTER`, `STRIPE_PRICE_PLUS` and `STRIPE_PRICE_PRO`), and the
Mac app held the same names and prices. A change to a plan's name, price,
lines or order meant a server deploy and a new app download, and a database
check fixed the three plan keys.

The repository's usual home for a fact several parts share is one JSON file
that tests and checks compare the parts against
([ADR 0003](0003-contract-format.md#consequences), `api/contract/`). A plan
is not like those facts: it has a Stripe Price outside the repository, an
admin changes it while the service runs, and existing subscribers hold it.

## Decision

The plans are rows of a `plans` table in the account service's database
(`accounts/db/migrate/20261202000003_create_plans.rb`,
`accounts/app/models/plan.rb`), edited by an admin on the admin Plans page
(`accounts/app/controllers/admin/plans_controller.rb`, AD-18 in
[the admin PRD](../admin/PRD.md)) and read by the Mac from
`GET /subscription/plans` (`accounts/config/routes.rb`,
`accounts/app/controllers/subscription_plans_controller.rb`).

- **The table.** A plan has a key, a name, an amount and currency, an
  interval (only `month`), up to eight lines of what it includes, a support
  line, a position, Offered, its Stripe Price and the Prices it used before.
  The key is read-only after creation (`attr_readonly :key`) and `none` is
  reserved for No subscription. Plans are never deleted: the migration
  replaces the fixed check on `subscriptions.plan` and
  `checkout_attempts.plan` with a foreign key to `plans.key`.
- **The seed.** The migration creates Starter, Plus and Pro, taking each
  Price id from `STRIPE_PRICE_<KEY>` in the environment it runs in. After
  it, no code reads those variables.
- **The price follows Stripe.** Saving a Price makes the service retrieve it
  from Stripe. It refuses a Price that is not active, not recurring monthly
  (interval count 1) or not licensed, and copies the amount and currency
  onto the plan (`Admin::PlansController`). A new price is a new Price; the
  former one stays in `former_stripe_price_ids`, and
  `Plan.key_for_price` maps either back to the plan, which `Billing` uses
  for the webhook and receipts, so subscribers keep their plan.
- **Offered and retired.** Checkout and Change plan accept only an offered
  plan (`SubscriptionsController#offered?`); `Billing.price_for` answers
  nothing for a retired or unknown one. The last offered plan cannot be
  retired (`Plan#one_plan_stays_offered`). Billing is configured only when
  the Stripe secrets are set and every offered plan has a Price
  (`Plan.billable?`).
- **The read.** `GET /subscription/plans` needs no session, answers every
  plan in order, retired ones with `offered: false`, and lists only
  `Plan::PUBLIC` fields plus the plan's features
  ([plan features](../subscription/plan-features.md)). No Stripe id is in
  it.
- **The app.** The Mac holds no plan name or price. It keeps the last list
  it read in `subscription-plans.json` beside the subscription state
  (`mac/Sources/LeverageAppServices/SubscriptionStore.swift`) and shows it
  when a read fails; with no list at all the page says the plans could not
  be read and offers Try again.
- **Audit.** Every admin save is an `AdminChange` (`plan_<field>`).

## Alternatives considered

**A shared fact file in the repository**, like the contract. It would put
the plans in one reviewed place, and the app could not drift from the
service. It was declined because every change to a plan would still be a
pull request, a service deploy and an app release, which is what the owner
wanted to end; and the file would hold a Stripe Price id that must match
Stripe's own record, with nothing in the repository to check it. A file the
Mac bundled would also show a stale price to any Mac not yet updated.

**Stripe as the source of plans**, reading Products and Prices from Stripe
at each request. It would remove the second copy of the price. It was not
built because Stripe does not hold what the app shows beyond the price: the
order, the includes lines, the support line, Offered, and the key
subscriptions store; each request would depend on Stripe's availability and
limits; and a retired plan's name must stay readable for its subscribers.
The table takes the price from Stripe once, when an admin saves it, and
keeps the rest itself.

**Keeping the fixed list in code**, as before. This is the state the owner
asked to leave.

## Consequences

- A plan's name, price, lines, order, a new plan or a retirement reaches
  every Mac when it next reads the list, with no deploy and no download.
- The service's database is the one home of the plans. A restore of the
  account database restores the plans; the Mac's cached list is not a
  backup of it.
- A plan's price cannot differ from what Stripe charges for the Price saved
  on it, but a Price changed or archived in Stripe afterwards is not
  noticed until an admin saves the plan again. This is not verified beyond
  the save path above.
- The migration's Price ids depend on the environment it runs in, so the
  production migration must run where `STRIPE_PRICE_*` are set. A new
  database loaded from `db/schema.rb` never runs the migration, so
  `db/seeds.rb` creates the same plans, from the same code, when `db:prepare`
  creates it and it has no plan. Without them the plans are created with no Price and billing stays off until an
  admin sets each one.
- Anything that read the old three-plan check or `Billing::PLANS` reads the
  table instead. New plans copy No subscription's feature rows
  (`Plan` `after_create`).
- A deployed Mac that predates #142 is not covered by this record.
