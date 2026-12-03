### Fixed

- Stripe events about one subscription that the service handles at the
  same moment no longer leave it showing an earlier state than Stripe's,
  such as a paid subscription shown as unpaid or as a declined payment.
  When the subscription keeps changing, the event is answered with an
  error and Stripe delivers it again.
- The account service now sends the currency of a declined payment with
  its amount. Showing amounts in a currency without minor units correctly
  on the Mac is a separate change.
