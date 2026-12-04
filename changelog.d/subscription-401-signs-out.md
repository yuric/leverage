### Fixed

- When the subscription service no longer accepts this Mac's sign-in, the
  Mac returns to Sign in, as it does when the account service refuses it,
  instead of showing the saved plan as current. This Mac's offline access
  is revoked even when its Keychain record cannot be read at that moment.
  A network failure, or a Keychain that cannot be read for a billing call,
  still keeps the saved plan and the session.
- The subscription saved on the Mac is shown only to the Leverage account
  it belongs to. It is hidden, not deleted, after any sign-out and from
  another account, and comes back with the owner's notes on a failed
  payment when the same account signs in. Notes saved by an earlier
  version are kept and go to the account that same failed payment is due
  for. A billing action or plan check whose sign-in ended sends nothing,
  and Start agents, Connect and Add token stop.
