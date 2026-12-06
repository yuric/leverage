### Fixed

- When Stripe still bills a subscription that Leverage for Mac doesn't show,
  so the account can't be deleted, the web deletion page now offers to open
  Stripe's billing portal, which shows your Stripe subscriptions, and the
  refusal's message says how to get there. Nothing is cancelled for you.
- A deletion refused because a subscription's first payment is still
  pending now says so, and that Stripe ends the subscription in about a day
  if it stays unpaid, instead of asking you to cancel a subscription the
  app doesn't show.
- The operator step that closes every Checkout request before a rollback
  now goes on past one account it can't close, closes the others, and
  still fails at the end.
