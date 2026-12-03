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
  API carries them, so a plan priced from a 5,000 UGX Stripe Price no
  longer reads UGX 500,000. Upgrading multiplies a UGX plan amount typed by
  hand (a plan with no Stripe Price) by 100, so its price reads as before,
  and names each UGX plan with a Price for the operator to check. The admin
  form's amount field says which unit it takes.
- A plan list kept on the Mac from an older service no longer changes how
  a receipt, the next payment or a declined payment is scaled.
