### Fixed

- The Subscription page's "Finish paying in your browser" sheet ends once
  the subscription service says the Checkout session expired with nothing
  paid, instead of waiting for ever if Checkout is abandoned; the page shows
  the plans again. The app only reads to find this out, and never ends a
  Checkout by itself. Its Cancel ends only the Checkout that sheet opened,
  never a newer one opened from another window or Mac.
