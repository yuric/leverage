# Subscription sandbox acceptance record

**Scope: P11, P18, P21 and P29 were verified locally against the Stripe
sandbox. This is not production acceptance. For P1 the public plan listing
was read from production. For P24 the return URL was read from code, and only
the 200 on the production return page was observed. The repository part of
P22 is a read-only scan.**

This is the record for tracker item P26. It follows the sandbox checks in the
[billing handoff](billing-handoff.md#owner-decisions-and-sandbox-acceptance).
Run date: 2026-12-05. Results use PASS, PARTIAL, BLOCKED or OWNER. OWNER
means only the owner can do it, with a signed-in browser, a device or
credentials the run did not have.

| Item | What | Result |
| --- | --- | --- |
| P1 | Plans listed and matched to sandbox Prices | PARTIAL |
| P11 | Cancel at the end of the paid period | PASS, test-clock step BLOCKED |
| P18 | Admin page: subscription, plan change, plan Price change | PASS |
| P21 | Customer email sync | PASS |
| P22 | Repository privacy scan | PARTIAL |
| P24 | Return URLs | PARTIAL |
| P29 | Admin plan change, and "No plan" | PASS |

## Environment

- The accounts service ran on localhost from origin/main
  `8d5f0eed31592b60276965d68e15a3d8143c4cbb`, built from
  `accounts/Dockerfile`. The code under test is `8d5f0eed`. This record was
  written later, on a branch cut from `977bd06d`, which was main at the time
  of writing. The service ran with its own Postgres 17.12 on a private
  network, in the development environment, published on localhost only.
  No worker was needed: every behaviour below runs in the web process or a
  `bin/rails` task.
- The Stripe key was a sandbox key. A check confirmed it was a test-mode key
  before each use. Every Stripe object the run created carries the tag
  `metadata[run]=orchestrator-p-track-20261205`. The webhook secret was a
  random local-only value, not the sandbox's own.
- Webhook deliveries were simulated. Stripe cannot reach localhost, so each
  event was a minimal body signed with the local secret in Stripe's scheme.
  A body with a bad signature was answered 400.
- The simulated events show that the sync code writes state fetched from
  Stripe: `Billing::Webhook` treats an event only as a signal, and the sync
  code re-fetches the named object from the sandbox. Real delivery by
  Stripe, Stripe's own signatures, event ordering and retries are untested
  here.
- Plans were seeded by calling the plans migration's own `seed_plans` with the
  three sandbox Price ids, because a fresh database loads `db/schema.rb` and
  the migration never runs (see F1). `Billing.configured?` was true and
  `livemode?` was false.
- Throwaway local accounts: one admin and users A and B. Each signed up with
  `POST /registration` and was verified with `rails runner`. The admin was
  promoted with `accounts:make_admin`.
- Binding: the service's `StripeCustomer.ensure!` creates an untagged
  Customer, which the run rules forbid. Each Customer was created through the
  API with the run tag, the local account id in its metadata and a Visa test
  card (succeeds) as the default payment method. It was then bound the way
  `ensure!` binds one: a `stripe_customers` row with livemode false.
  Subscriptions were created through the API. Checkout was not used,
  because completing it means typing into a Stripe-hosted page (see the
  owner list).
- Test clocks: BLOCKED. `POST /v1/test_helpers/test_clocks` answered
  "Permission denied" and said that enabling Test Clocks Write
  (`billing_clock_write`) on the key would allow the request. No clock was
  created.

## Plans and Prices (P1)

Result: PARTIAL. The public listing and the sandbox Prices match. The link
from each plan to its Price is an owner item.

On 2026-12-05, a public `GET https://accounts.ageoflever.com/subscription/plans`
listed four offered plans, all in usd per month. Each matches an active
sandbox Price (livemode false) on an active Product.

| Plan | Amount in cents | Sandbox Price |
| --- | --- | --- |
| Starter | 700 | `price_…(Starter)` |
| Plus | 2000 | `price_…(Plus)` |
| Pro | 10000 | `price_…(Pro)` |
| AI Studio | 40000 | `price_…(AI Studio)` |

The `stripe_price_id` of each plan shows only on `/admin/plans`, which needs
the owner's signed-in browser. The local run used the first three Prices.

## P11. Cancel at the end of the paid period

Result: PASS for the cancel path and for the end at period end. The
test-clock step is BLOCKED.

The Mac app sends `X-Leverage-Billing-Review: 1` on every billing call
(`mac/Sources/LeverageKit/HostedSubscriptionClient.swift`). It cancels with
`POST /subscription/review {operation: cancel}`, then
`POST /subscription/confirm {token}`. `POST /subscription/cancel` is the
endpoint of older builds and answers 409 to this header.

The key lacks `billing_clock_write`, so no test clock was possible. Instead,
subscription `sub_…(B)` was created on Starter with
`billing_cycle_anchor` set 12 minutes ahead. Its paid period ran 20:39:38 to
20:51:36 UTC, so the real period end arrived in real time. The first invoice,
`in_…(B)`, was paid for $0.00 because the 12-minute
proration rounds to zero.

Steps, on Customer `cus_…(B)`:

1. `customer.subscription.created` was delivered (200). The row was Starter,
   active, with the card summary showing Visa.
2. `POST /session` minted the native bearer for local user B.
   `GET /subscription` with the review header answered `active`, plan
   starter, `renews_on 2026-12-05T20:51:36Z`, management `renewing`.
3. `POST /subscription/cancel` with the review header answered 409 "Review
   this subscription before cancelling it." This is expected for this client.
4. `POST /subscription/review {"operation":"cancel"}` answered 200: action
   cancel, `period_ends_at 2026-12-05T20:51:36Z`, `adjustment_cents 0`.
   `POST /subscription/confirm` answered 200 with status `cancelled`, plan
   starter, `ends_on 2026-12-05T20:51:36Z` and management condition `ending`.
5. In Stripe: `cancel_at_period_end: true`, `cancel_at: 1796503896` (the
   period end), status active. `GET /subscription` without the header (older
   builds) answered `cancelled` with the same `ends_on`.
6. Real time passed the period end. In Stripe: `status: canceled`,
   `ended_at: 1796503896` (the period end), `canceled_at` at the confirm
   time. The local row, before any event, was still `active` with
   `cancel_at_period_end=true`.
7. `customer.subscription.deleted` was delivered (200). The row became
   `canceled`, `ended_at 2026-12-05T20:51:36Z`. The
   activity log showed `started`, `cancellation_requested actor=customer` and
   `ended`.
8. `GET /subscription` with the review header answered status `none` with
   management condition `ended` and the same end date. Without the header it
   answered `{"status":"none"}`. A further `review cancel` answered 409.

Not run: the `GET /subscription` self-heal (`Changes.reconcile_expiry`
re-reads Stripe once the stored period end has passed). The webhook arrived
before any `GET`, so that path was not exercised.

## P18. Admin page: subscription, plan change, plan Price change

Result: PASS. The Price change ran in a second local database, as explained
below.

Customer `cus_…(A)` held subscription `sub_…(A)`, created
on Starter. Its first invoice, `in_…(A)`, was paid at
$7.00. `customer.subscription.created` was delivered (200).

1. Visible. `/admin/users/<A>/plans`, signed in as the admin, shows the
   subscription id, plan Starter, $7 USD per month, Active, the current
   period, the next payment, the card as the app displays it ("Card · Visa
   ending in 4242"), the paid invoice and the activity "Subscription
   started". `/admin/users` lists each account's plan.
2. Plan change as its own admin action. `GET .../change_plan?plan=plus`, then
   `POST` (quote: "Plus costs $20 per month", estimated next-invoice
   adjustment $13 USD), then `PATCH` with the signed confirmation. It
   answered 303 to the plans page with "Subscription updated."
   - Stripe: the item's price is `price_…(Plus)` (Plus) and
     `metadata.plan=plus`.
   - Service: plan `plus`, amount 2000. The activity `plan_changed
     starter→plus actor=admin` and an `AdminChange` of kind `plan` were
     recorded.
   - `GET /subscription` with A's bearer: `active`, plan plus, next payment
     3300 usd ($20 plus $13 proration).
3. A plan's Price change on `/admin/plans`, shown in `GET /subscription/plans`.
   - The main local database holds all three sandbox Prices. Setting Plus's
     Price to the Pro Price answered 422 "belongs to another plan", and
     nothing changed. A plan also keeps its former Prices. With only three
     Prices, none can move inside one database without creating a new Price,
     which the run rules forbid.
   - So the check ran in a second local database on the same Postgres. Its
     plans were seeded with the Pro Price empty. A local admin was added.
     `PATCH /admin/plans/plus` with `stripe_price_id =
     price_…(Pro)` (a sandbox Price, read from Stripe and
     never modified) answered 303 "Saved the Plus plan."
   - The plan row then held that Price, with
     `former_stripe_price_ids = [price_…(Plus)]` and amount
     10000. `AdminChange` rows `plan_stripe_price_id` and
     `plan_amount_cents` were recorded.
   - `GET /subscription/plans` showed `plus=2000 usd` before and
     `plus=10000 usd` after. No app download is involved; the endpoint reads
     the table.

## P21. Customer email sync

Result: PASS.

The implemented direction is local account to Stripe Customer only.
`AdminChange.update_profile!` sets `stripe_email_pending`, then
`User#sync_stripe_email!` runs `customers.update(email:)` with the key
`email-<id>-<revision>-<sha>`. `customer.updated` is handled by
`Sync.customer!`, which re-syncs only the subscription snapshot. It never
writes the account's email.

Steps, on Customer `cus_…(A)`. The real admin profile save was driven
in-process, as in P29:

1. An admin changed A's email with Stripe reachable. It answered 303 "Saved
   … profile." `stripe_email_pending` was false and the Stripe Customer's
   email equalled the new local email.
2. The tagged Customer's email was changed in Stripe to a different address
   and `customer.updated` was delivered (200). The local email did not
   change and pending stayed false. Stripe to local does not sync, by
   design.
3. An admin changed A's email again, with `Stripe::CustomerService#update`
   made to raise `APIConnectionError`. It answered 303 with the alert "Stripe
   didn't answer, so the Stripe email is still pending." The local email was
   the new one, `stripe_email_pending` was true, the Stripe email differed,
   and one pending row existed.
4. `bin/rails accounts:sync_stripe_emails` (the local equivalent of
   `infra/accounts/run-job.sh sync-stripe-emails`) exited 0. Pending rows
   fell to 0 and the Stripe Customer's email equalled the local one.

## P22. Repository privacy scan (repository part)

Result: PARTIAL. The repository part is done: no secret; one personal
address in commit metadata (524 commits). The logs and the Stripe event log
are owner items.

Scope: `origin/main` at `8d5f0eed31592b60276965d68e15a3d8143c4cbb`, 3135
tracked files and 1450 commits of history, read-only.

Method: regular expressions, no dedicated scanner. The current tree was
searched with `git grep -n -I -E '<pattern>' origin/main -- .`. History was
searched per pattern with `git log origin/main --all -G'<pattern>'`, and each
hit was located with `git show <commit>`. Digit runs of 13 to 19 digits were
passed through a Luhn check. Committer and author fields were read with
`git log --format`. The patterns covered Stripe secret, restricted and
publishable keys, webhook secrets, AWS key ids and secret keys, card numbers,
security codes, Stripe Customer and PaymentMethod ids, Stripe-hosted receipt,
invoice, checkout and portal URLs, and email addresses.

| Class | Verdict |
| --- | --- |
| Stripe secrets (`sk_`, `rk_`, `whsec_`) | Clean in tree and history. Matches are bare prefixes in docs and code, or values generated at runtime. |
| Publishable keys | Clean. |
| AWS secrets and private keys | Clean in tree and history. `ASIAEXAMPLE…` values in tests are placeholders. |
| Card numbers | Test cards only. Two test files hold literal Stripe test card numbers because they prove a card scanner catches them: `accounts/test/integration/subscription_secrets_test.rb` (introduced in 20ac44e3) and `mac/Tests/LeverageKitTests/SubscriptionTests.swift` (introduced in 0e15eb49). |
| Security codes | Test fixtures only, in the same Ruby test. They are Stripe-style dummy values. |
| Stripe ids and hosted URLs | Made-up placeholder ids only, in test code and stubs. No real id or receipt or checkout URL. |
| Email addresses | No customer address in the current tree. The project's public contact and sender addresses are expected. History holds two public project contacts quoted in a research note. |
| Commit metadata | The committer field of 524 commits holds one real personal address. See the owner list. |

If the owner wants the card-number rule applied literally, the two test
files are the only places to change. They could build the numbers at runtime.

Not covered by the scan: CloudWatch logs, the Stripe event log and request
logs, application tables that mirror Stripe objects, and local or CI
artefacts outside git. These are owner items.

## P24. Return URLs

Result: PARTIAL. The return URL was read from code, and the production return
page was observed to answer 200. The hand-sent receipt was waived by the owner
and is unproven.

Checkout's `success_url` and `cancel_url`
(`accounts/app/models/checkout_request.rb:32-33`) and the portal's
`return_url` (`billing/portal.rb:38`) all come from `Billing.return_url`,
which is `https://accounts.ageoflever.com/subscription/return`. The value is
built from the `default_url_options` in `production.rb:13`. Only the 200 from
the production return page was observed; the URLs were not captured from a
real Checkout or portal session.

The sandbox receipt, sent by hand from the Dashboard and received by email,
was waived by the owner (2026-12-05) and was not run.

## P29. Admin plan change, and "No plan"

Result: PASS. The lost answer was simulated in-process, as described.

### A plan change whose answer is lost after Stripe applied it

The admin controller and `Billing::Changes.confirm` have no timeout seam. So
the real admin controller ran in-process (`rails runner` with an
`ActionDispatch::Integration::Session`, signed in through `/session`, with
real CSRF tokens). `Stripe::SubscriptionService#update` was wrapped to send
the real update to Stripe and then raise `Stripe::APIConnectionError`. This
simulates a read timeout after Stripe accepted the change.

1. Before: local plan plus. The review for Plus to Starter quoted an
   estimated next-invoice adjustment of $-13 USD.
2. `PATCH change_plan` with the answer lost returned 503 "Stripe could not
   confirm the result. Check the subscription and review again."
   - Stripe had applied it: the item's price was
     `price_…(Starter)` (Starter) and `metadata.plan=starter`.
   - The local row still showed plus/2000. The transaction rolled back and
     the review was still stored.
3. The same confirmation was re-submitted, with no simulated failure. It
   returned 409 "This review is no longer available. Review the subscription
   again." Re-checking the terms re-read Stripe and the local row became
   starter/700. There was no second Stripe write: the Customer's pending
   invoice items were exactly two proration pairs, one for starter to plus
   and one for plus to starter.
4. A new review for Starter returned 409 "This subscription cannot be
   changed", since it was already on Starter.
5. `customer.subscription.updated` was delivered (200) and the row stayed
   starter. `GET /subscription` answered `active`, starter, `next_payment 700`.
6. An `AdminChange` of kind `plan` was recorded for each attempt, 3 in total
   for A. The existing test in `admin_plans_test.rb` ("billing failures
   preserve … the audit of each confirmed attempt") expects this.

See F2 for the activity actor of the recovered change.

### "No plan" from admin

In `Admin::UsersController#review_plan`, `plan=none` maps to the action
`cancel`. `ChangeReview.parameters` then sends only
`cancel_at_period_end: true`. The subscription ends at the period end. It is
not cancelled now.

1. `GET` and `POST /admin/users/<A>/change_plan` with `plan=none` gave the
   review "End at period end. Access continues through Jan 5, 2027, 20:39
   UTC. The customer can resume renewal before then." `PATCH` answered 303
   "Subscription updated."
2. In Stripe: `cancel_at_period_end: true`, `cancel_at: 1799181576` (the
   period end), status active, price still Starter.
3. `GET /subscription` with the review header answered `cancelled`, plan
   starter, `ends_on 2027-01-05T20:39:36Z`, management condition `ending`.
   The activity log showed `cancellation_requested actor=admin`. The admin
   list showed "Starter, ending".

## Findings

- **F1 (low; deployment and docs).** On an empty database, `bin/rails
  db:prepare` (and, on this Rails, `db:migrate`) loads `db/schema.rb`. The
  `CreatePlans` migration body never runs, so the `plans` table stays empty
  whatever `STRIPE_PRICE_*` holds. `db/seeds.rb` seeds only `PlanFeature`
  defaults, and billing stays off until an admin creates plans. The
  accounts README and `infra/accounts/README.md` step 5 say the Price ids
  "seed the plans table once, when its migration runs". That holds only for a
  database that existed before the migration, as production does. A fresh
  environment, such as a new stack or a database rebuilt from schema, gets no
  plans. This record
  stands as observed on that run; `db/seeds.rb` and the release job's `accounts:seed_plans` now create the three
  plans on a database that has none, from the same `STRIPE_PRICE_*` values.
- **F2 (low; audit attribution; reasoned from code, partly observed).** After
  an admin plan change whose answer is lost, re-submitting the same
  confirmation re-syncs the row through `ChangeReview.terms` and
  `Sync.apply!(remote)` with no `source`. `History.transitions!` therefore
  records nothing, and `Changes.confirm` destroys the review before it
  answers 409. Suppose Stripe's real `customer.subscription.updated` (with
  `previous_attributes` and the `subscription-review-<id>` idempotency key)
  arrives after that re-submit. `History.reviewed_actor` can no longer find
  the review, so the `plan_changed` activity is recorded with the actor
  unknown, not admin. If the event arrives before the re-submit, which is the
  usual case, it is attributed to the admin. Observed locally: with minimal
  simulated events that carry no `previous_attributes`, the plus to starter
  change has no `plan_changed` row at all. Part of that comes from the
  simulation, since real events carry `previous_attributes`. Fixed since:
  the re-submit, or a newer review, marks the review consumed and keeps it,
  so the event names the admin or customer in either order. The tests are
  in `admin_plans_test.rb` and `subscription_management_test.rb`, with
  Stripe stubbed; the sandbox run was not repeated.

The key's missing `billing_clock_write` permission is recorded under P11 and
in the owner list.

## Created and deleted sandbox objects

| Object | Id | Fate |
| --- | --- | --- |
| Test clocks | none: creation refused (403, `billing_clock_write`) | not created |
| Customer A | `cus_…(A)` | deleted (`deleted: true` on read-back) |
| Customer B | `cus_…(B)` | deleted (`deleted: true` on read-back) |
| PaymentMethod on A, from a Visa test card (succeeds) | `pm_…(A)` | removed with Customer A |
| PaymentMethod on B, from a Visa test card (succeeds) | `pm_…(B)` | removed with Customer B |
| Subscription A | `sub_…(A)` | cancelled by `DELETE`, status canceled |
| Subscription B | `sub_…(B)` | ended at period end, status canceled |
| Invoices, Stripe-created and untagged | `in_…(A)` (A, $7 paid), `in_…(B)` (B, $0 paid) | kept by Stripe, on deleted Customers |
| Proration invoice items, Stripe-created | 4 pending items on A from the two plan changes | removed with Customer A |
| Checkout Sessions | none created | |

Afterwards, a Customer search by the run tag returned 0, and both tagged
subscriptions read as canceled. The existing Products, Prices and the portal
configuration were only read, never modified.

Simulated local events: subscription created (A), subscription created (B),
subscription updated (A), customer updated (A) and subscription deleted (B).

Local teardown: the compose project is down. Its containers, network, volume
(both local databases) and the built image were removed. The local signing
secret, env file, key config and bearer files were deleted. Nothing from
the run was committed.

## Waived by the owner, not proven

- P4 and P5: pay with a Visa test card (succeeds) on a signed build of the
  Mac app, and record the evidence. Waived (owner, 2026-12-05): not run;
  unproven.
- P0: the configuration audit in the Stripe Dashboard. Waived (owner,
  2026-12-05): not run; unproven.
- P24: send the sandbox receipt by hand from the Dashboard and check the
  email. Waived (owner, 2026-12-05): not run; unproven.

## Still for the owner

- P11 and P7: add Test Clocks Write (`billing_clock_write`) to the restricted
  sandbox key, or create a driver key with it, to run P11's clock step and P7.
- P1: view `/admin/plans` on production to confirm each plan's
  `stripe_price_id`.
- P22: search the CloudWatch logs and the Stripe event log and request logs
  for card data, secrets, Customer and PaymentMethod ids, receipt and
  checkout URLs, and customer addresses.
- P22: the committer field of 524 commits holds a real personal address.
  Removing it needs a history rewrite. That is the owner's call.
- Production runs of P11, P18, P21 and P29. This record covers the sandbox
  only.
