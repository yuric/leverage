### Fixed

- Sign-up, sign-out, password reset and email verification on the Leverage
  account website work in browsers. The pages sent no referrer, so
  browsers posted their forms with an empty origin, which the security
  check refused.
