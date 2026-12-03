### Fixed

- The Subscription page shows receipts, the next payment and a declined
  payment in the currency's own units: a receipt of 1500 yen reads ¥1,500,
  not ¥15, and a next payment in another currency is shown as the service
  reports it instead of the plan's price. A fraction is no longer rounded
  away: 123456 forint minor units read HUF 1,234.56, not HUF 1,235.
- The account service names a declined payment's currency, and the
  Subscription page and Needs you show the amount in it; a service that
  names none is read as dollars, as before.
- A Ugandan shilling amount Stripe reports is read in hundredths, as
  Stripe's API carries it, so a 5,000 UGX receipt or payment no longer
  reads UGX 500,000. A plan that takes its amount from a 5,000 UGX Stripe
  Price stores 5000, in whole shillings, as plans typed by hand always
  have; no stored amount changes. The admin form's amount field says which
  unit it takes.
