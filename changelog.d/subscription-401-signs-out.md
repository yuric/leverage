### Fixed

- When the subscription service no longer accepts this Mac's sign-in, the
  Mac returns to Sign in, as it does when the account service refuses it,
  instead of showing the saved plan as current. A network failure, or a
  Keychain that cannot be read, still keeps the saved plan and the
  session.
- The subscription saved on the Mac is shown only to the Leverage account
  it belongs to. It is hidden, not deleted, after any sign-out and from
  another account, and comes back with the owner's notes on a failed
  payment when the same account signs in. A plan check that finds the
  sign-in refused stops Start agents, Connect and Add token.
