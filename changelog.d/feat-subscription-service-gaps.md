### Added

- The Subscription page lists your receipts, newest first, each with its
  date, amount, plan and a View link to Stripe's invoice page. The next
  payment shows the amount Stripe will charge, with tax and any plan
  change included (FR-012, FR-013).

### Changed

- Change plan and Cancel subscription now take effect from the app's own
  sheets, without Stripe asking again in the browser. A plan change adds
  the difference to, or credits it on, the next payment; cancelling ends
  the subscription with the paid period, whose date the app also shows
  while a payment is due (FR-014, FR-015).
