### Fixed

- The Subscription page shows receipts, the next payment and a declined
  payment in the currency's own units: a receipt of 1500 yen reads ¥1,500,
  not ¥15, and a next payment in another currency is shown as the service
  reports it instead of the plan's price. A fraction is no longer rounded
  away: 123456 forint minor units read HUF 1,234.56, not HUF 1,235.
- The account service names a declined payment's currency, and the
  Subscription page and Needs you show the amount in it; a service that
  names none is read as dollars, as before.
- A plan that takes its amount from a Ugandan shilling Stripe Price, which
  Stripe carries in hundredths, stores it in whole shillings, as plans
  typed by hand always have: a 5,000 UGX Price is stored as 5000, not
  500000. Saving a plan on the admin page reads its Price again, so a
  shilling plan stored before reads right once it is saved. A next payment
  Stripe previews in shillings is read in its hundredths, beside the plan's
  price in whole shillings: both read UGX 5,000.
- Saving a plan writes its Price, currency and amount together, so two
  admins changing a plan's Price at once cannot leave one Price's amount
  on the other.
- The admin form's amount field lists the currencies entered in whole
  units; every other one, ISK included, takes hundredths.
