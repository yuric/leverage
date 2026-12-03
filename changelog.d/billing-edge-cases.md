### Fixed

- Two Stripe events about one subscription that arrive at the same moment
  can no longer leave the service showing the earlier of the two states it
  read, such as a paid subscription still shown as unpaid.
- A declined payment in the subscription state now names its currency, so
  an amount in a currency without minor units can be shown correctly.
