### Fixed

- The Subscription page shows receipts, the next payment and a declined
  payment in the currency's own units: a receipt of 1500 yen reads ¥1,500,
  not ¥15, and a next payment in another currency is shown as the service
  reports it instead of the plan's price. A fraction is no longer rounded
  away: 123456 forint minor units read HUF 1,234.56, not HUF 1,235.
- The account service names a declined payment's currency, and the
  Subscription page and Needs you show the amount in it; a service that
  names none is read as dollars, as before.
- The account service counts Ugandan shillings in hundredths, as Stripe's
  API carries them, so a 5,000 UGX plan no longer reads UGX 500,000.
