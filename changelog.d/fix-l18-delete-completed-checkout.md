### Fixed

- Deleting a hosted account no longer goes ahead while a Checkout an earlier
  release marked complete has no recorded subscription. The deletion reads
  the session from Stripe first, and is refused while Stripe would still
  bill the subscription it started, or, until Stripe names one, to be tried
  again (FR-086).
