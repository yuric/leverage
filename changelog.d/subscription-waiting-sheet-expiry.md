### Fixed

- The Subscription page's "Finish paying in your browser" sheet ends once
  the subscription service says the Checkout session expired with nothing
  paid, instead of waiting for ever if Checkout is abandoned; the page shows
  the plans again. The app only reads to find this out, and never ends a
  Checkout by itself. Its Cancel ends only the Checkout that sheet opened,
  never a newer one opened from another window or Mac: when the
  subscription service cannot name that Checkout, Cancel says so with Try
  again, and the sheet ends when the Checkout expires. When Checkout was
  paid but the plan does not show yet, the sheet offers Done.
