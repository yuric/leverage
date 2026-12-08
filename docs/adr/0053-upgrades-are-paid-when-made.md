# 0053. Upgrades are paid when they are made

Status: Accepted

This ADR records how a customer's change between two paid plans is
charged. It supersedes decision 4 of
[ADR 0023](0023-the-subscription-service.md) and the alternative that
ADR rejected, "Charging the proration at once", for upgrades only.
The owner decided it on 2026-12-08; it is his own decision, not an
overnight ruling.

## Context

ADR 0023 decision 4 makes every plan change use Stripe's default
proration, `proration_behavior=create_prorations`. The difference is
added to, or credited on, the next invoice, and nothing is charged at
the moment of the change. FR-014 said only that choosing another plan
changes the subscription.

A test-mode subscription showed what this means for an upgrade. A
customer who paid the first month of the cheapest plan moved to the
most expensive one the same month. Stripe issued no invoice for any of
the changes. The difference waited as pending proration items for the
renewal, about a month away, while the higher plan's features (FR-191)
were on from the moment of the change. If the renewal payment then
fails, Smart Retries keep the plan on for up to 14 more days before
Stripe cancels it (ADR 0023, decision 3). An upgrade can therefore give
up to about six weeks of a higher plan without payment. Cancelling does
not avoid the charge, since Stripe still collects the proration at the
end of the period (ADR 0023 addendum, decision 4), but the charge can
still fail.

## Decision

1. **A customer's upgrade is charged when it is made.** A change or a
   switch (FR-014) to a plan whose price per period is higher than the
   current one is sent with `proration_behavior=always_invoice` and
   `payment_behavior=pending_if_incomplete`
   ([Pending updates](https://docs.stripe.com/billing/subscriptions/pending-updates)),
   with the review's pinned `proration_date`. Stripe invoices this
   change's prorations at once and charges the subscription's payment
   method. The subscription moves to the new price only when that invoice
   is paid; until then the change is a pending update and the customer
   keeps the current plan. The route of released Mac builds that predate
   change review, `POST /subscription/plan`, does the same.
2. **A downgrade is unchanged.** A change to a cheaper plan keeps
   `create_prorations`: the unused time is credited on the next invoice
   and nothing is refunded at once. An admin's plan change also keeps
   it, as FR-097 says, and a complimentary upgrade (grant) and the return
   to the paid plan keep `proration_behavior=none`.
3. **Upgrade and downgrade are judged by price.** The service compares
   the two prices' `unit_amount`. Change review already refuses a target
   whose currency, interval or interval count differs from the current
   price, so the amounts are comparable.
4. **The review says what is charged now.** The review answer carries
   `charged_now`. For an upgrade, `adjustment_cents` is the amount charged
   at once; otherwise it is on the next payment, and a negative amount is
   a credit. The amount comes from the same pinned `create_prorations`
   preview and line filter as before, not from an `always_invoice`
   preview: in test mode the upgrade's invoice held only this change's
   prorations and left earlier pending proration items for the renewal,
   while an `always_invoice` preview included them.
5. **A failed upgrade charge leaves the plan as it was.** If the charge
   is declined or needs authentication, the subscription stays active on
   its current price with a `pending_update`, and Stripe voids the invoice
   and drops the update when it expires, about 23 hours later. The
   service answers 402 with the code `upgrade_payment_failed` or
   `upgrade_needs_authentication`, read from the invoice's payment intent
   (`requires_action`), and the invoice's Stripe page, where the customer
   can pay it or confirm it with the bank. The app offers Update for the
   payment method and that page, keeping the failure and invoice link in
   place after opening the portal so the customer can still pay the invoice
   when they return, until the subscription changes. Stripe's
   `invoice.payment_failed` for the upgrade's own invoice, while the update
   is pending, records no payment due, so the Needs you "Card declined"
   item does not open: nothing on the current plan is due. A renewal that
   fails meanwhile is still a payment due. Change review, Change plan,
   Cancel (`POST /subscription/cancel`), and account deletion refuse a
   subscription with a pending update, which matters: in test mode, another
   update of the items voided the pending one and its invoice, and a
   pending switch's open invoice could still be paid and restart renewal.
6. **The plan's metadata is kept.** The drafts of this ADR said Stripe
   refuses `metadata` on a pending update. On API version
   `2026-11-18.endive` it does not: Stripe's documentation lists
   `metadata` among a pending update's parameters, and in test mode it was
   accepted, applied at once with a paid upgrade, and applied with the
   update when a pending invoice was paid later. An upgrade therefore
   sends `metadata[plan]` as every change does, so the subscription's
   metadata never names a plan it is not on. The service still reads the
   plan from the item's price, never from metadata.
7. **A switch restarts renewal in the same pending update.** A switch
   sends `cancel_at_period_end=false` with the upgrade. Stripe documents
   it for pending updates, and in test mode it was held in
   `pending_update` and applied with the price when the invoice was paid.
   A declined switch therefore leaves the subscription ending on its
   current plan, with nothing half done, so the update is not split.
8. **An inline price never rides a pending update.** Only the return to
   the paid plan sends `price_data` (a restored archived price), and that
   action is never charged now. Test mode accepted `price_data` with
   `pending_if_incomplete`, but Stripe's list of a pending update's
   parameters does not name it, so nothing relies on it.

## Verification in test mode

On 2026-12-07, with the service's test-mode restricted key, a Customer and
subscriptions made for the purpose and Stripe's test payment methods, on
API version `2026-11-18.endive`. Everything made was cancelled, voided,
detached or deleted afterwards.

- With `pm_card_visa`, an upgrade from the $7 plan to the $20 plan with
  `items`, `always_invoice`, `pending_if_incomplete`, `proration_date` and
  `expand` changed the price at once and paid a `subscription_update`
  invoice of the $13 difference. The same request with `metadata` was
  accepted too.
- With a card that is declined when charged (`pm_card_chargeCustomerFail`;
  `pm_card_chargeDeclined` cannot be attached to a Customer), the
  subscription stayed active on the $7 price with `pending_update` set,
  and the invoice stayed open with a hosted page. Paying it later applied
  the price and the metadata.
- With `pm_card_authenticationRequired`, the same: `pending_update` set,
  the invoice open with a hosted page, and its payment intent in
  `requires_action`.
- A switch with `cancel_at_period_end=false` and a declined card kept the
  subscription ending, with the restart held in `pending_update`; paying
  the invoice applied both.
- A later update of the items, sent while an upgrade was pending, voided
  the pending update and its invoice.

## Alternatives considered

- **Keep ADR 0023's default for upgrades.** Fewer charges, but the
  exposure above stays on live keys.
- **`always_invoice` without `pending_if_incomplete`.** The plan changes
  at once even when the charge fails, leaving an open invoice; this only
  moves the exposure from the renewal to the change.
- **`always_invoice` for downgrades too.** Stripe would then issue a
  credit note or customer balance mid-month for every downgrade, which
  adds work and support for no gain in exposure.
- **Change the plan only at the next renewal** (a subscription
  schedule). It avoids prorations entirely, but a customer who upgrades
  waits up to a month for the features they paid for.
- **Split a switch into a restart and a pending upgrade.** A declined
  charge would then leave renewal on at the old price, which the
  customer did not ask for.

## Consequences

- An upgrade produces an extra mid-month invoice and receipt, which the
  Subscription page's receipts list shows (FR-012).
- Stripe Tax applies to that invoice as to any other.
- A card that needs authentication (3-D Secure) cannot complete an
  upgrade from the app alone; the customer completes it on Stripe's
  hosted invoice page, which the service links, or the update lapses.
- After a declined upgrade, Change plan stays refused until the customer
  pays the invoice or Stripe drops the update, about 23 hours later.
  Updating the payment method does not retry the charge by itself.
- The Mac app shows the review's charged-now amount and the 402 answer;
  an older build shows the 402 as an answer it does not understand.
- Existing pending proration items on subscriptions changed before this
  ADR are left as they are and are collected at renewal.
