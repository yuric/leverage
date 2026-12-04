### Fixed

- The subscription read serves the saved subscription when a refresh
  keeps being overtaken by other writes, instead of failing.
- A record conflict while handling a Stripe event now answers an error, so
  Stripe delivers the event again, instead of being taken for a repeat.
- Asking whether Checkout is blocked no longer writes; the refresh that
  learns a subscription ended schedules the inspection.
