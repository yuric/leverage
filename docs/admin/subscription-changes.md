# Subscription changes

This document defines customer renewal and per-user plan management under
FR-014, FR-015 and FR-097.

## Who can change an ongoing subscription

| State | Customer | Admin |
| --- | --- | --- |
| Renewing | Review and change plan, or end at period end. | Review and change plan, end at period end, or revoke now. |
| Scheduled to end at period end | Resume at the subscription’s existing price, or switch to an offered plan and explicitly renew. | Grant a higher-priced plan through the existing end date free of charge, or revoke now. |
| Payment due, paused or custom end date | Follow payment recovery or the displayed end date. A purchase requires an eligible subscription. | Inspect dates and payment state, or review immediate revocation. |
| Ended | Choose an offered plan through Checkout. | Inspect history. The customer authorizes the next subscription. |

A customer can resume an ordinary period-end cancellation requested by
support. Resume keeps a grandfathered price. Changing away from a retired
plan uses an offered price. Prices, term, access date and proration are
checked again before accepting a confirmation. A later expiry leads back
to the picker. Only one ongoing subscription can result.

## Changing plans after a complimentary upgrade

Stripe classic billing can credit the full value of a complimentary
upgrade. During that paid term the customer or admin can review **Return
to the paid plan**. This restores the original paid price with no charge
or credit and preserves the current renewal decision. A further reviewed
plan change then uses the original paid price to calculate proration. A
customer who keeps the complimentary plan can also choose to renew it at
its displayed price. Ordinary changes resume when that new term starts.
If Stripe archived the original flat licensed price, the review discloses
a subscription-specific replacement with the same product, amount,
currency, billing interval and tax treatment. The plan catalog stays
unchanged. Classic grants require a Stripe portal configuration that
cannot prorate price or quantity changes or immediate cancellations,
including through a portal session already open. Keep that setting while
the grant is active. If the portal configuration changes, new portal
sessions return `portal_unavailable_during_grant` and the customer sees
a message to contact support. Stripe flexible billing bases its credits on
the invoiced price.

## Immediate revocation

The confirmation identifies the user, plan, date, currency, adjustment
and refund destination. Immediate revocation ends access to the paid plan.
The next online refresh applies the new state on the Mac. The workspace
data stays on the Mac. Renewing, changing and purchasing are independent
of refund delivery after Stripe confirms cancellation and collection has
been settled.

Settlement uses the unused paid value net of unbilled changes, discounts,
tax, prior credits and refunds. Cash returns to its original method, up
to the eligible cash actually collected. Credit-funded value returns to
the eligible balance. The same unused time can be compensated once.
For a 30-day tax-free term, a change from $10 to $30 halfway through and
revocation after 20 days yields $0 cash if the upgrade is still unbilled.
Reversing those prices yields $13.33 when $30 was paid in full.

Unconfirmed funding or a dispute requires review before returning funds.
A timeout, delayed debit or webhook replay must never double the return.
The customer and admin can see the refund state independently of access.

## History on the user profile

Show signup and subscription start, paid period, renewal or end date,
cancellation request and actual end as separate facts. Show masked
payment method, invoice amounts, currency, status and available receipts.
List plan transitions, payments, payment-method changes, revocations and
refunds across subscriptions. Report the actor when known. Label older
gaps and prior attempts whose outcome is unknown. The service keeps the
existing admin audit distinct from confirmed billing activity.
