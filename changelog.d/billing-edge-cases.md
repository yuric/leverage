### Fixed

- Stripe events about one owner's subscription that the service handles at
  the same moment no longer leave it showing an earlier state than
  Stripe's, such as a paid subscription shown as unpaid or as a declined
  payment.
- Reopening a paid Checkout while Stripe's completion event is being
  handled no longer fails on a database deadlock.
- A Checkout request whose answer from Stripe was lost is asked for again
  with the same key on the next try, so Stripe answers the session it
  already created instead of creating a second one.
- The account service now sends the currency of a declined payment with
  its amount. Showing amounts in a currency without minor units correctly
  on the Mac is a separate change.
