### Fixed

- Stripe events about one owner's subscription that the service handles at
  the same moment no longer leave it showing an earlier state than
  Stripe's, such as a paid subscription shown as unpaid or as a declined
  payment.
- Reopening a paid Checkout while Stripe's completion event is being
  handled no longer fails on a database deadlock.
- A Checkout whose answer from Stripe was lost, or whose handling stopped
  before the answer was recorded, is asked for again exactly as it was
  first sent, so Stripe answers the session it already created instead of
  creating a second one. A Checkout made before an admin changed the
  plan's Price is expired, also when its page was already open, and the
  owner's Checkout opens at the plan's Price now. Stripe's Checkout page
  is where the owner sees the price they pay.
- A Checkout that Stripe failed no longer stops the owner from choosing
  a plan, cancelling the Checkout or deleting the account.
- Choosing two different plans at the same moment leaves the later
  choice's Checkout open instead of an error, and cancelling a Checkout
  no longer closes one chosen a moment later on another Mac.
- Deleting an account no longer asks Stripe to create a Checkout that
  was never sent, and waits up to five minutes when one may still be on
  its way.
- An account with a live Checkout open is no longer deleted while the
  service runs without its Stripe key, and the subscription read then
  fails instead of answering that there is no subscription. Without only
  the webhook signing secret, the read still answers the subscription.
- The account service now sends the currency of a declined payment with
  its amount. Showing amounts in a currency without minor units correctly
  on the Mac is a separate change.
