### Fixed

- Account deletion no longer stays refused for good when Stripe no longer
  holds an open checkout's session: once the Customer's subscriptions show
  nothing that Stripe would still bill, the checkout is set aside and the
  deletion goes on (FR-086).
- When account deletion is refused on the Mac because a subscription is
  still running, Settings shows the account service's own message, which
  says how to reach Stripe's billing portal (FR-086).
